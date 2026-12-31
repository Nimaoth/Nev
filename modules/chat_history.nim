#use layout command_service text_editor_component input_handler markdown_renderer
import std/[base64, json, math, options, sets, strutils, tables]
from std/unicode import runeLen
import service, view, platform
from scripting_api import Backend
import input_handler/input_handler
from nuigi import UiBuilder, UiImageId, UiNodeId
from nuigi/widgets/anchored_virtuallist import UiAnchoredVirtualListStorage, UiListViewportPosition
from nuigi/widgets/dynamic_virtuallist import UiDynamicVirtualListStorage
from nuigi/widgets/textfield import TextBoxEnterBehavior, TextBoxResult,
  TextBoxFillX, TextBoxFitY, TextBoxWrap, TextBoxStorage

const currentSourcePath2 = currentSourcePath()
include module_base

{.push gcsafe, raises: [].}

type
  ChatRole* = enum
    User, Assistant, Tool, System

  ChatBlockKind* = enum
    Text, Heading, Code, Output, Image, Interaction, Custom

  ChatStepStatus* = enum
    StepUnknown, StepPending, StepCompleted, StepFailed

  ChatInteractionChoice* = object
    id*: string
    label*: string
    description*: string

  ChatFormFieldKind* = enum
    FormText, FormNumber, FormInteger, FormBoolean, FormSelect, FormMultiSelect

  ChatFormField* = object
    id*, label*, description*: string
    kind*: ChatFormFieldKind
    required*: bool
    choices*: seq[ChatInteractionChoice]
    defaultValue*: JsonNode
    minLength*, maxLength*, minItems*, maxItems*: Option[int]
    minimum*, maximum*: Option[float64]

  ChatFormError* = object
    fieldId*, message*: string

  ChatInteractionResponse* = object
    choiceId*: string
    freeform*: string
    rejected*: bool
    cancelled*: bool
    formValues*: JsonNode

  ChatImageState* = enum
    ImagePending, ImageLoaded, ImageFailed

  ChatImageObj = object
    data: string ## Encoded bytes until the texture is created.
    mimeType*: string
    state*: ChatImageState
    error*: string
    image*: UiImageId ## Texture owned by this object; destroyed when the last reference drops.
    width*, height*: int
    accounted: int ## Bytes counted against the shared image budget.

  ChatImage* = ref ChatImageObj
    ## Inline image owned by its blocks. Copies of a block share it, and the texture is
    ## released when the last snapshot or view referencing it goes away.

  ChatStepKind* = enum
    StepKindNone, StepRead, StepEdit, StepDelete, StepMove, StepSearch, StepExecute,
    StepFetch, StepThink, StepSwitchMode, StepPlan, StepOther

  ChatFileChange* = enum
    FileChangeUnknown, FileModified, FileAdded, FileDeleted, FileRenamed

  ChatFileRef* = object
    ## A file a step read or changed. Agent supplied, so never fetched or opened implicitly.
    path*: string ## Absolute, or relative to the session working directory.
    oldPath*: string ## Previous location of a renamed file.
    line*: int ## One-based first affected line; zero when unknown.
    change*: ChatFileChange
    added*, removed*: int ## Changed line counts; negative when unknown.

  ChatBlock* = object
    id*: string ## Stable within its message; generated when omitted.
    kind*: ChatBlockKind
    text*: string ## Body, image description, or custom-renderer payload.
    language*: string
    title*: string
    subtitle*: string ## Short step detail (file, command, query) shown next to the title.
    stepKind*: ChatStepKind ## Selects the step icon.
    files*: seq[ChatFileRef] ## Structured file references shown as links in step details.
    sessionLink*: string ## Session (e.g. a subagent transcript) the step links to.
    initiallyCollapsed*: bool
    isThinking*: bool ## Reasoning or intermediate work grouped under the run summary.
    stepStatus*: ChatStepStatus
    startedAt*, finishedAt*: float64 ## Unix seconds; zero means unavailable.
    image*: UiImageId ## Borrowed texture; its owner must keep it alive while displayed.
    owned*: ChatImage ## Owned inline image; takes precedence over `image` when set.
    imageWidth*, imageHeight*: float32
    premultipliedAlpha*: bool
    svgSource*: string ## Optional alternative to a borrowed image.
    choices*: seq[ChatInteractionChoice]
    isForm*: bool
    formFields*: seq[ChatFormField]
    allowFreeform*: bool
    allowReject*: bool
    allowCancel*: bool
    overlay*: bool ## Present pending interactions above the composer, not in history.
    render*: proc(b: var UiBuilder, text: string) {.gcsafe, raises: [].}
      ## Custom content must size the current node, normally with fillX/fitY.

  ChatMessage* = object
    id*: string ## Stable message identity; generated when omitted.
    role*: ChatRole
    author*: string
    checkpointId*: string ## Optional opaque checkpoint identifier for an adapter.
    blocks*: seq[ChatBlock]

  ChatSessionEntry* = object
    id*: string
    title*: string
    source*: string
    providerId*: string ## Provider instance owning the session; `source` is used when empty.
    status*: string
    location*: string
    updatedAt*: float64 ## Unix seconds; zero means unavailable.

  ChatSessionSourceError* = object
    source*: string
    providerId*: string ## Provider instance the error belongs to; `source` is used when empty.
    message*: string

  ChatSessionProvider* = object
    id*, label*: string
    connected*: bool ## False while the provider still has to be started.
    canCreate*: bool ## Sessions can be created once the provider is connected.

  ChatPresentationStatus* = enum
    ChatReady, ChatLoading, ChatDisconnected, ChatFailed

  ChatActivity* = enum
    ChatActivityUnknown, ChatActivityIdle, ChatActivityActive

  ChatSubagentState* = enum
    SubagentUnknown, SubagentRunning, SubagentRequiresAction, SubagentIdle, SubagentFailed

  ChatSubagent* = object
    ## A delegated agent. Its transcript is a read-only session `sessionId`.
    sessionId*, parentSessionId*, agentId*: string
    title*, role*, description*, cwd*: string
    spawnMessageId*: string ## Parent message holding the tool call that started it.
    state*: ChatSubagentState
    stopReason*: string ## Why the last foreground work stopped, when reported.
    canCancel*: bool ## The agent accepts a cancel request for this subagent.

  ChatModelOption* = object
    id*, name*: string

  ChatConfigChoice* = object
    value*, name*, description*, group*: string

  ChatConfigOption* = object
    id*, name*, description*, category*, kind*, currentValue*: string
    choices*: seq[ChatConfigChoice]

  ChatCommand* = object
    name*, description*, inputHint*: string

  ChatUsage* = object
    contextUsed*, contextSize*: int64 ## Tokens; zero size means unknown.
    hasCost*: bool
    cost*: float64
    currency*: string
    model*: string
    modelId*: string
    models*: seq[ChatModelOption] ## Selectable models; empty if switching is unsupported.
    configOptions*: seq[ChatConfigOption]
    hasConfigOptions*: bool
    currentMode*: string
    modes*: seq[ChatConfigChoice]

  ChatSessionIdentity* = object
    providerId*, sessionId*, location*, context*: string
    providerName*, sessionName*: string

  ChatPromptHistory* = ref object
    prompts*: seq[string]

  ChatPromptBlockKind* = enum
    PromptText, PromptImage, PromptFile

  ChatPromptBlock* = object
    kind*: ChatPromptBlockKind
    text*: string ## PromptText body.
    name*: string ## Display name (file name).
    path*: string ## Absolute path of the source file; may be empty.
    mimeType*: string
    data*: string ## Raw image bytes, kept only until the prompt is sent.
    sizeBytes*: int
    width*, height*: int ## Image dimensions.

  ChatPrompt* = object
    ## Provider-independent prompt: text first, then attachments in order.
    blocks*: seq[ChatPromptBlock]

  ChatAttachmentPolicy* = object
    allowImages*, allowFiles*: bool

  ChatPromptSubmitted* = proc(view: ChatHistoryView, prompt: ChatPrompt)
    {.gcsafe, raises: [].}

  ChatSessionSelected* = proc(view: ChatHistoryView, sessionId: string)
    {.gcsafe, raises: [].}

  ChatCancelRequested* = proc(view: ChatHistoryView)
    {.gcsafe, raises: [].}

  ChatModelSelected* = proc(view: ChatHistoryView, modelId: string)
    {.gcsafe, raises: [].}

  ChatConfigSelected* = proc(view: ChatHistoryView, configId, value: string)
    {.gcsafe, raises: [].}

  ChatSessionsRequested* = proc(view: ChatHistoryView, loadMore: bool)
    {.gcsafe, raises: [].}

  ChatSessionCreateRequested* = proc(view: ChatHistoryView, providerId, location: string)
    {.gcsafe, raises: [].}

  ChatInteractionResponded* = proc(view: ChatHistoryView, messageId, blockId: string,
    response: ChatInteractionResponse) {.gcsafe, raises: [].}

  ChatHistoryRow = tuple[message, content, run: int]

  ChatThinkingRun = object
    id: string
    completed: bool
    steps: seq[ChatHistoryRow]

  ChatStepTiming = object
    startedAt, finishedAt: float64

  ChatGuide = object
    ## Indent line of an expanded block; clicking it collapses the block.
    id: string
    runId: string ## Set for the guide of an expanded run.
    key: tuple[message, content: string] ## Otherwise the expanded step/details key.

  ChatFormFieldDraft = object
    included: bool
    value: JsonNode
    text: string

  ChatFormDraft = ref object
    fields: Table[string, ChatFormFieldDraft]
    errors: seq[ChatFormError]

  ChatHistoryView* = ref object of View
    messages: seq[ChatMessage]
    connectionInteractions: seq[ChatMessage]
    rows: seq[ChatHistoryRow] ## content: -1 = prompt actions, -2 = run summary.
    userRows: seq[int] ## Rendered user blocks, in row order.
    thinkingRuns: seq[ChatThinkingRun]
    expandedRuns: Table[string, bool]
    hoveredGuide: string ## Indent guide highlighted this frame (shared by all rows of a block).
    hoveredGuideNext: string
    stepTimings: Table[tuple[message, content: string], ChatStepTiming]
    runTimings: Table[string, ChatStepTiming]
    lastTimerSecond: int64
    list: UiAnchoredVirtualListStorage
    revealLatest: bool
    restoreViewport: bool
    savedViewport: UiListViewportPosition
    draft: string
    attachments: seq[ChatPromptBlock]
    thumbnails: Table[string, ChatImage] ## Previews of image attachments, by `thumbnailKey`.
    attachmentPolicy: ChatAttachmentPolicy
    promptHistory: ChatPromptHistory
    historyEntries: seq[string]
    historyIndex: int
    historyDraft: string
    promptStorage: TextBoxStorage
    commands: seq[ChatCommand]
    commandSelection: int
    commandDismissed: bool
    commandDraft: string
    commandPromptFocused: bool
    commandEpoch: uint64
    expanded: Table[tuple[message, content: string], bool]
    interactionDrafts: Table[tuple[message, content: string], string]
    formDrafts: Table[tuple[message, content: string], ChatFormDraft]
    selectedOverlay: tuple[message, content: string]
    selectedOverlayIndex: int
    notifiedOverlays: HashSet[tuple[message, content: string]]
    showSessions: bool
    notice: string
    nextContentId: uint64
    sessions: seq[ChatSessionEntry]
    sessionErrors: seq[ChatSessionSourceError]
    sessionsLoading: bool
    sessionsHaveMore: bool
    sessionProviders: seq[ChatSessionProvider]
    sessionTreeState: RootRef ## `ChatSessionTreeState` with the tree view, created on demand.
    sessionTreeDirty: bool ## The item tree has to be rebuilt because its inputs changed.
    sessionTreeAutoExpanded: HashSet[string]
    sessionTreeExpandRequested: bool
    sessionListRequested: bool
    newSessionProvider: string
    newSessionLocation: string
    newSessionError: string
    sessionCreationNotice: string
    creatingSession: bool
    presentationStatus: ChatPresentationStatus
    statusMessage: string
    activity: ChatActivity
    managedByAgentChat*: bool
    sessionIdentity*: ChatSessionIdentity
    cancelAvailable: bool
    parentSessionId*: string ## Set while showing a read-only subagent transcript.
    parentTitle*: string
    subagents*: seq[ChatSubagent]
    onOpenSessionRequested*: ChatSessionSelected
    usage: ChatUsage
    onSessionsRequested*: ChatSessionsRequested
    onSessionProviderStartRequested*: ChatSessionSelected
    onProviderSessionsRequested*: ChatSessionSelected ## Refreshes the sessions of one provider.
    onSessionListClosed*: ChatCancelRequested
    onSessionCreateRequested*: ChatSessionCreateRequested
    onSessionCreateCancelled*: ChatCancelRequested
    onPromptSubmitted*: ChatPromptSubmitted
    onSessionSelected*: ChatSessionSelected
    onCancelRequested*: ChatCancelRequested
    onModelSelected*: ChatModelSelected
    onConfigSelected*: ChatConfigSelected
    onModeSelected*: ChatModelSelected
    configMenuOpen: string
    onInteractionResponded*: ChatInteractionResponded
    onConnectionInteractionResponded*: ChatInteractionResponded
    onRendered*: proc(view: ChatHistoryView) {.gcsafe, raises: [].}
    onForkRequested*: ChatPromptAction
    onRestoreCheckpointRequested*: ChatPromptAction
    selectionReference: string
    selectionLabel: string
    inputHandler: EventHandler
    promptNodeId: UiNodeId
    interactionInputNodes: seq[UiNodeId]
    interactionInputSessionList: bool
    commandMatches: seq[ChatCommand]
    commandList: UiDynamicVirtualListStorage
    commandFollowSelection: bool

  ChatPromptAction* = proc(view: ChatHistoryView, messageIndex: int,
    message: ChatMessage) {.gcsafe, raises: [].}
    ## Called at the boundary immediately before the selected user prompt.

const
  MaxPromptAttachments* = 10
  MaxPromptFileBytes* = 20 * 1024 * 1024
  MaxPromptAttachmentBytes* = 30 * 1024 * 1024 ## Total bytes of all attachments.
  MaxChatImageEncodedBytes* = 8 * 1024 * 1024
  MaxChatImagePixels* = 16_000_000
  MaxChatImageDimension* = 8192
  MaxChatImageBudgetBytes* = 128 * 1024 * 1024 ## Encoded plus texture bytes of all live images.

{.push rtl.}
proc chatImageCreate(mimeType, base64Data: string): ChatImage
proc chatImageRelease(image: var ChatImageObj)
proc chatImageLoad(image: ChatImage)
proc chatImageRetainedBytes(): int
{.pop.}

proc `=destroy`(image: var ChatImageObj) =
  chatImageRelease(image)

proc newChatImage*(mimeType, base64Data: string): ChatImage =
  ## Validates the encoded image against the format, size, dimension and shared budget
  ## limits without decoding it. A rejected image has state `ImageFailed` and an `error`.
  chatImageCreate(mimeType, base64Data)

proc load*(image: ChatImage) =
  ## Decodes and uploads a pending image. Does nothing without a GPU backend.
  chatImageLoad(image)

proc retainedImageBytes*(): int =
  chatImageRetainedBytes()

proc textPrompt*(text: string): ChatPrompt =
  ## One-block text prompt; empty text yields an empty prompt.
  if text.len > 0:
    result.blocks.add ChatPromptBlock(kind: PromptText, text: text)

proc hasImages*(prompt: ChatPrompt): bool =
  for item in prompt.blocks:
    if item.kind == PromptImage:
      return true

proc hasAttachments*(prompt: ChatPrompt): bool =
  for item in prompt.blocks:
    if item.kind != PromptText:
      return true

proc isEmpty*(prompt: ChatPrompt): bool =
  for item in prompt.blocks:
    if item.kind != PromptText or item.text.strip.len > 0:
      return false
  true

proc plainText*(prompt: ChatPrompt): string =
  ## Text blocks joined by newlines; file blocks become `@path` references.
  ## Images have no text form and are skipped.
  for item in prompt.blocks:
    let part = case item.kind
      of PromptText: item.text
      of PromptFile: "@" & (if item.path.len > 0: item.path else: item.name)
      of PromptImage: ""
    if part.len > 0:
      if result.len > 0:
        result.add '\n'
      result.add part

proc compareIntegerToFloat(value: BiggestInt, bound: float64): int =
  let rounded = value.float64
  if rounded < bound:
    return -1
  if rounded > bound:
    return 1
  if bound >= 9223372036854775808.0:
    return -1
  if bound <= -9223372036854775808.0:
    return if value == BiggestInt.low: 0 else: 1
  let exactBound = BiggestInt(bound)
  cmp(value, exactBound)

proc validateChatForm*(fields: seq[ChatFormField], values: JsonNode): seq[ChatFormError] =
  if values == nil or values.kind != JObject:
    return @[ChatFormError(message: "Expected form values.")]
  for field in fields:
    let value = values{field.id}
    var error = ""
    if value == nil:
      if field.required:
        error = "This field is required."
    else:
      case field.kind
      of FormText:
        if value.kind != JString:
          error = "Enter text."
        else:
          let length = value.getStr().runeLen
          if field.minLength.isSome and length < field.minLength.get:
            error = "Text is too short."
          elif field.maxLength.isSome and length > field.maxLength.get:
            error = "Text is too long."
      of FormNumber, FormInteger:
        if (field.kind == FormInteger and value.kind != JInt) or
            (field.kind == FormNumber and value.kind notin {JInt, JFloat}):
          error = if field.kind == FormInteger: "Enter a whole number." else: "Enter a number."
        else:
          let number = if value.kind == JInt: value.getBiggestInt().float64 else: value.getFloat()
          if classify(number) in {fcNan, fcInf, fcNegInf}:
            error = "Enter a finite number."
          elif (field.minimum.isSome and classify(field.minimum.get) in {fcNan, fcInf, fcNegInf}) or
              (field.maximum.isSome and classify(field.maximum.get) in {fcNan, fcInf, fcNegInf}):
            error = "The numeric bounds are invalid."
          elif field.minimum.isSome and
              (if field.kind == FormInteger:
                compareIntegerToFloat(value.getBiggestInt(), field.minimum.get) < 0
              else: number < field.minimum.get):
            error = "Value is below the minimum."
          elif field.maximum.isSome and
              (if field.kind == FormInteger:
                compareIntegerToFloat(value.getBiggestInt(), field.maximum.get) > 0
              else: number > field.maximum.get):
            error = "Value is above the maximum."
      of FormBoolean:
        if value.kind != JBool:
          error = "Choose yes or no."
      of FormSelect:
        var found = false
        if value.kind == JString:
          for choice in field.choices:
            if choice.id == value.getStr():
              found = true
              break
        if not found:
          error = "Choose an available option."
        else:
          let length = value.getStr().runeLen
          if field.minLength.isSome and length < field.minLength.get:
            error = "Text is too short."
          elif field.maxLength.isSome and length > field.maxLength.get:
            error = "Text is too long."
      of FormMultiSelect:
        if value.kind != JArray:
          error = "Choose available options."
        else:
          var seen = initTable[string, bool]()
          for item in value:
            var found = false
            if item.kind == JString and not seen.hasKey(item.getStr()):
              for choice in field.choices:
                if choice.id == item.getStr():
                  found = true
                  seen[item.getStr()] = true
                  break
            if not found:
              error = "Choose available options without duplicates."
              break
          if error.len == 0 and field.minItems.isSome and value.len < field.minItems.get:
            error = "Choose more options."
          elif error.len == 0 and field.maxItems.isSome and value.len > field.maxItems.get:
            error = "Choose fewer options."
    if error.len > 0:
      result.add ChatFormError(fieldId: field.id, message: error)
  for id, _ in values:
    var found = false
    for field in fields:
      if field.id == id:
        found = true
        break
    if not found:
      result.add ChatFormError(fieldId: id, message: "Unknown field.")

{.push rtl.}
proc chatHistoryNew(): ChatHistoryView
proc chatHistorySetMessages(self: ChatHistoryView, messages: seq[ChatMessage])
proc chatHistorySetConnectionInteractions(self: ChatHistoryView, messages: seq[ChatMessage])
proc chatHistorySyncMessages(self: ChatHistoryView, messages: seq[ChatMessage])
proc chatHistoryAppendMessage(self: ChatHistoryView, message: ChatMessage)
proc chatHistoryInsertMessage(self: ChatHistoryView, message: ChatMessage,
  beforeId: string): bool
proc chatHistoryUpdateMessage(self: ChatHistoryView, messageId: string,
  message: ChatMessage): bool
proc chatHistoryRemoveMessage(self: ChatHistoryView, messageId: string): bool
proc chatHistoryInsertBlock(self: ChatHistoryView, messageId: string,
  content: ChatBlock, beforeId: string): bool
proc chatHistoryUpdateBlock(self: ChatHistoryView, messageId, blockId: string,
  content: ChatBlock): bool
proc chatHistoryRemoveBlock(self: ChatHistoryView, messageId, blockId: string): bool
proc chatHistorySetSessions(self: ChatHistoryView, sessions: seq[ChatSessionEntry],
  loading: bool, errors: seq[ChatSessionSourceError], hasMore: bool)
proc chatHistorySetPresentationStatus(self: ChatHistoryView,
  status: ChatPresentationStatus, message: string)
proc chatHistorySetCancelAvailable(self: ChatHistoryView, available: bool)
proc chatHistorySetActivity(self: ChatHistoryView, activity: ChatActivity)
proc chatHistorySetUsage(self: ChatHistoryView, usage: ChatUsage)
proc chatHistorySetCommands(self: ChatHistoryView, commands: seq[ChatCommand])
proc chatHistoryShowSessionList(self: ChatHistoryView)
proc chatHistoryShowConversation(self: ChatHistoryView)
proc chatHistorySetSessionProviders(self: ChatHistoryView, providers: seq[ChatSessionProvider],
  defaultLocation: string)
proc chatHistorySetSessionCreationStatus(self: ChatHistoryView, creating: bool, error: string)
proc chatHistorySetPromptHistory(self: ChatHistoryView, history: ChatPromptHistory)
proc chatHistorySetAttachmentPolicy(self: ChatHistoryView, policy: ChatAttachmentPolicy)
proc chatHistoryAddAttachment(self: ChatHistoryView, path: string): string
proc chatHistoryRemoveAttachment(self: ChatHistoryView, index: int)
proc chatHistoryRestorePrompt(self: ChatHistoryView, prompt: ChatPrompt)
proc chatHistoryAttachmentCount(self: ChatHistoryView): int
{.pop.}

proc new*(_: typedesc[ChatHistoryView]): ChatHistoryView =
  ## Creates an empty, agent-independent history view.
  chatHistoryNew()

proc setMessages*(self: ChatHistoryView, messages: seq[ChatMessage]) =
  ## Replaces the history and scrolls to the latest content.
  chatHistorySetMessages(self, messages)

proc setConnectionInteractions*(self: ChatHistoryView, messages: seq[ChatMessage]) =
  chatHistorySetConnectionInteractions(self, messages)

proc syncMessages*(self: ChatHistoryView, messages: seq[ChatMessage]) =
  ## Applies a snapshot, following the end or retaining the visible stable row anchor.
  chatHistorySyncMessages(self, messages)

proc appendMessage*(self: ChatHistoryView, message: ChatMessage) =
  ## Follows new content only when the reader is already at the end.
  chatHistoryAppendMessage(self, message)

proc insertMessage*(self: ChatHistoryView, message: ChatMessage,
    beforeId = ""): bool =
  ## Inserts a message before another message, or appends when beforeId is empty.
  chatHistoryInsertMessage(self, message, beforeId)

proc updateMessage*(self: ChatHistoryView, messageId: string,
    message: ChatMessage): bool =
  ## Replaces one message while retaining its stable identity.
  chatHistoryUpdateMessage(self, messageId, message)

proc removeMessage*(self: ChatHistoryView, messageId: string): bool =
  ## Removes one message and its content rows.
  chatHistoryRemoveMessage(self, messageId)

proc insertBlock*(self: ChatHistoryView, messageId: string, content: ChatBlock,
    beforeId = ""): bool =
  ## Inserts a content block before another block, or appends when beforeId is empty.
  chatHistoryInsertBlock(self, messageId, content, beforeId)

proc updateBlock*(self: ChatHistoryView, messageId, blockId: string,
    content: ChatBlock): bool =
  ## Replaces one block while retaining its stable identity.
  chatHistoryUpdateBlock(self, messageId, blockId, content)

proc removeBlock*(self: ChatHistoryView, messageId, blockId: string): bool =
  ## Removes one content block.
  chatHistoryRemoveBlock(self, messageId, blockId)

proc setSessions*(self: ChatHistoryView, sessions: seq[ChatSessionEntry],
    loading = false, errors: seq[ChatSessionSourceError] = @[],
    hasMore = false) =
  ## Replaces the generic session-list snapshot, including independent source errors.
  chatHistorySetSessions(self, sessions, loading, errors, hasMore)

proc showSessionList*(self: ChatHistoryView) =
  ## Switches to the provider-neutral session list.
  chatHistoryShowSessionList(self)

proc showConversation*(self: ChatHistoryView) =
  chatHistoryShowConversation(self)

proc setSessionProviders*(self: ChatHistoryView, providers: seq[ChatSessionProvider],
    defaultLocation = "") =
  ## Sets every provider shown in the session tree, connected or not.
  chatHistorySetSessionProviders(self, providers, defaultLocation)

proc setSessionCreationStatus*(self: ChatHistoryView, creating: bool, error = "") =
  chatHistorySetSessionCreationStatus(self, creating, error)

proc setPresentationStatus*(self: ChatHistoryView,
    status: ChatPresentationStatus, message = "") =
  ## Sets a backend-neutral connection/loading status displayed by the view.
  chatHistorySetPresentationStatus(self, status, message)

proc setCancelAvailable*(self: ChatHistoryView, available: bool) =
  ## Controls whether the generic cancel callback is presented.
  chatHistorySetCancelAvailable(self, available)

proc setActivity*(self: ChatHistoryView, activity: ChatActivity) =
  ## Sets the provider's current execution state independently of connection status.
  chatHistorySetActivity(self, activity)

proc setUsage*(self: ChatHistoryView, usage: ChatUsage) =
  ## Sets context and credit usage shown below the composer.
  chatHistorySetUsage(self, usage)

proc setCommands*(self: ChatHistoryView, commands: seq[ChatCommand]) =
  chatHistorySetCommands(self, commands)

proc setPromptHistory*(self: ChatHistoryView, history: ChatPromptHistory) =
  chatHistorySetPromptHistory(self, history)

proc setAttachmentPolicy*(self: ChatHistoryView, policy: ChatAttachmentPolicy) =
  ## Selects which attachment types the composer accepts; none by default.
  chatHistorySetAttachmentPolicy(self, policy)

proc addAttachment*(self: ChatHistoryView, path: string): string =
  ## Validates and attaches a local file. Returns an error message, or "" on success.
  ## Failures never alter the draft.
  chatHistoryAddAttachment(self, path)

proc removeAttachment*(self: ChatHistoryView, index: int) =
  chatHistoryRemoveAttachment(self, index)

proc attachmentCount*(self: ChatHistoryView): int =
  chatHistoryAttachmentCount(self)

proc restorePrompt*(self: ChatHistoryView, prompt: ChatPrompt) =
  ## Puts a prompt whose submission failed back into the composer. The text is only
  ## restored if the draft is still empty; attachments are re-added unless duplicated.
  chatHistoryRestorePrompt(self, prompt)

when implModule:
  import std/[algorithm, json, options, os, sets, strutils, tables]
  from std/times import fromUnix, local, format, DateTime, Time, `$`, `<`, `-`, now, toTime, toUnix, epochTime
  import misc/[custom_logger, id, jsonex, myjsonutils, custom_async]
  import nuigi/debug/profiler
  import layout/[layout, layouts], command_service, config_provider, platform, view_panel
  import document, document_editor, text_editor_component
  import markdown_renderer
  import nimsumtree/[arc, rope]
  import nuigi
  import custom_widgets, tree_table_session, tree_view
  import misc/[item_tree, item_tree_filter]
  import nuigi/widgets/tree_table
  import nuigi/core/[arena, array_view]
  import nuigi/core/vecmath as nuiMath
  import nuigi/rendering/mesh
  import nuigi/widgets
  import nuigi/layout/flex
  import nuigi/widgets/anchored_virtuallist
  import nuigi/widgets/dynamic_virtuallist

  logCategory "chat-history"

  var gChatHistoryView: ChatHistoryView

  proc selectionReference(path: string, selection: Range[Point]): (string, string) =
    if path.len == 0:
      return ("", "")
    let name = path.splitPath.tail
    if selection.a == selection.b:
      return (path, name)
    let first = min(selection.a, selection.b)
    let last = max(selection.a, selection.b)
    let reference = path & ":" & $(int(first.row) + 1) & ":" & $(int(first.column) + 1) &
      "-" & $(int(last.row) + 1) & ":" & $(int(last.column) + 1)
    var label = name & ":" & $(int(first.row) + 1)
    if last.row != first.row:
      label.add "-" & $(int(last.row) + 1)
    (reference, label)

  proc editorSelectionReference(editor: DocumentEditor): (string, string) =
    if editor == nil or editor.currentDocument == nil:
      return ("", "")
    let doc = editor.currentDocument
    if doc.filename.len == 0:
      return ("", "")
    let textEditor = editor.getTextEditorComponent()
    if textEditor.isNone or textEditor.get.selections.len == 0:
      return ("", "")
    let path = if not doc.vfs.isNil: doc.localizedPath() else: doc.filename
    selectionReference(path, textEditor.get.selections[^1])

  proc currentSelectionReference(layout: LayoutService): (string, string) =
    let current = layout.getActiveEditor(includeCommandLine = false, includePopups = false)
    if current.isSome:
      return editorSelectionReference(current.get)
    let views = layout.allViews
    for i in countdown(views.high, 0):
      let view = views[i]
      if view of EditorView:
        return editorSelectionReference(view.EditorView.editor)
    ("", "")

  proc updateSelectionReference(self: ChatHistoryView, layout: LayoutService) =
    let (reference, label) = currentSelectionReference(layout)
    if self.selectionReference != reference or self.selectionLabel != label:
      self.selectionReference = reference
      self.selectionLabel = label
      self.markDirty()

  proc addSelectionReference(self: ChatHistoryView) =
    if self.selectionReference.len == 0:
      return
    if self.draft.len > 0 and not self.draft[^1].isSpaceAscii:
      self.draft.add ' '
    self.draft.add self.selectionReference
    self.markDirty()

  proc getChatHistoryView(): ChatHistoryView =
    let layout = getServiceChecked(LayoutService)
    let current = layout.tryGetCurrentView().get(nil)
    if current != nil and current of ChatHistoryView:
      return current.ChatHistoryView
    for view in layout.allViews:
      if view of ChatHistoryView and layout.isViewVisible(view):
        return view.ChatHistoryView
    for view in layout.allViews:
      if view of ChatHistoryView:
        return view.ChatHistoryView
    {.cast(gcsafe).}:
      gChatHistoryView

  proc atLatest(self: ChatHistoryView): bool =
    if self.list == nil or self.rows.len == 0:
      return true
    let visible = self.list.visibleItemRange()
    visible.last == self.rows.high and
      self.list.itemViewportTop(self.rows.high) + self.list.itemHeight(self.rows.high) <=
        self.list.viewportHeight + 1

  proc collectRows(self: ChatHistoryView) =
    prof("chatHistory.collectRows")
    let now = epochTime()
    var stepTimings = initTable[tuple[message, content: string], ChatStepTiming]()
    var runTimings = initTable[string, ChatStepTiming]()
    var previousRuns = initTable[string, bool]()
    for run in self.thinkingRuns:
      previousRuns[run.id] = run.completed
    self.thinkingRuns = @[]
    self.rows.setLen(0)
    self.userRows.setLen(0)
    var activeRuns = initTable[string, bool]()
    var first = 0
    while first < self.messages.len:
      var last = first + 1
      while last < self.messages.len and self.messages[last].role != User:
        inc last
      var run = ChatThinkingRun(id: self.messages[first].id,
        completed: last < self.messages.len or self.activity == ChatActivityIdle)
      var runTiming = self.runTimings.getOrDefault(run.id)
      if not run.completed and self.activity == ChatActivityActive and runTiming.startedAt == 0:
        runTiming.startedAt = now
      if run.completed and runTiming.startedAt > 0 and runTiming.finishedAt == 0:
        runTiming.finishedAt = now
      if not run.completed:
        runTiming.finishedAt = 0
      var lastWork = (message: -1, content: -1)
      for index in first ..< last:
        for content, item in self.messages[index].blocks:
          if item.kind != Interaction and
              (item.isThinking or self.messages[index].role == Tool):
            lastWork = (index, content)
      var ordinary: seq[ChatHistoryRow]
      var insertion = -1
      for index in first ..< last:
        let message = self.messages[index]
        if message.role == User and message.checkpointId.len > 0 and
            (self.onForkRequested != nil or self.onRestoreCheckpointRequested != nil):
          ordinary.add (index, -1, -1)
        if message.blocks.len == 0:
          continue
        for content, item in message.blocks:
          if item.kind == Interaction and item.overlay:
            continue
          if item.kind != Interaction and
              (item.isThinking or message.role == Tool or
                (message.role == Assistant and (index, content) < lastWork)):
            if insertion < 0:
              insertion = ordinary.len
            run.steps.add (index, content, self.thinkingRuns.len)
          else:
            ordinary.add (index, content, -1)
      if run.steps.len > 0:
        for stepIndex, step in run.steps:
          let message = self.messages[step.message]
          let content = message.blocks[step.content]
          let key = (message.id, content.id)
          var timing = self.stepTimings.getOrDefault(key)
          if content.startedAt > 0:
            timing.startedAt = content.startedAt
          if content.finishedAt > 0:
            timing.finishedAt = content.finishedAt
          let active = not run.completed and
            (content.stepStatus == StepPending or
              (content.stepStatus == StepUnknown and stepIndex == run.steps.high))
          if active and self.activity == ChatActivityActive and timing.startedAt == 0:
            timing.startedAt = now
          if not active and timing.startedAt > 0 and timing.finishedAt == 0:
            timing.finishedAt = now
          stepTimings[key] = timing
          if timing.startedAt > 0:
            if runTiming.startedAt == 0 or timing.startedAt < runTiming.startedAt:
              runTiming.startedAt = timing.startedAt
            if run.completed:
              runTiming.finishedAt = max(runTiming.finishedAt, timing.finishedAt)
        let wasCompleted = previousRuns.getOrDefault(run.id)
        if run.completed and not wasCompleted:
          self.expandedRuns[run.id] = false
          for step in run.steps:
            let message = self.messages[step.message]
            self.expanded[(message.id, message.blocks[step.content].id)] = false
        elif not run.completed and wasCompleted:
          self.expandedRuns[run.id] = true
        let expanded = self.expandedRuns.getOrDefault(run.id, not run.completed)
        activeRuns[run.id] = expanded
        let runIndex = self.thinkingRuns.len
        self.thinkingRuns.add run
        for index in 0 .. ordinary.len:
          if index == insertion:
            self.rows.add (run.steps[0].message, -2, runIndex)
            if expanded:
              self.rows.add run.steps
          if index < ordinary.len:
            self.rows.add ordinary[index]
      else:
        self.rows.add ordinary
      runTimings[run.id] = runTiming
      first = last
    for index, row in self.rows:
      if row.content >= 0 and self.messages[row.message].role == User:
        self.userRows.add index
    self.expandedRuns = activeRuns
    self.stepTimings = stepTimings
    self.runTimings = runTimings

  proc newContentId(self: ChatHistoryView, prefix: string): string =
    prof("chatHistory.newContentId")
    while true:
      inc self.nextContentId
      result = prefix & $self.nextContentId
      var exists = false
      for message in self.messages:
        if message.id == result:
          exists = true
          break
        for content in message.blocks:
          if content.id == result:
            exists = true
            break
        if exists:
          break
      if not exists:
        return

  proc normalizeMessage(self: ChatHistoryView, message: var ChatMessage,
      exceptIndex = -1) =
    prof("chatHistory.normalizeMessage")
    var usedMessages = initHashSet[string]()
    for index, existing in self.messages:
      if index != exceptIndex:
        usedMessages.incl(existing.id)
    if message.id.len == 0 or message.id in usedMessages:
      if message.id in usedMessages:
        log lvlError, "Duplicate chat message ID: ", message.id
      message.id = self.newContentId("message-")
      while message.id in usedMessages:
        message.id = self.newContentId("message-")

    var usedBlocks = initHashSet[string]()
    for content in message.blocks.mitems:
      if content.id.len == 0 or content.id in usedBlocks:
        if content.id in usedBlocks:
          log lvlError, "Duplicate chat block ID in message ", message.id, ": ", content.id
        content.id = self.newContentId("block-")
        while content.id in usedBlocks:
          content.id = self.newContentId("block-")
      usedBlocks.incl(content.id)

  proc rowIdentity(self: ChatHistoryView, index: int):
      tuple[message, content: string, prompt, summary: bool] =
    let row = self.rows[index]
    result.message = self.messages[row.message].id
    result.prompt = row.content == -1
    result.summary = row.content == -2
    if row.content == -2:
      result.message = self.thinkingRuns[row.run].id
      result.content = "run-summary"
    if row.content >= 0 and row.content < self.messages[row.message].blocks.len:
      result.content = self.messages[row.message].blocks[row.content].id

  type ChatViewportAnchor = object
    position: UiListViewportPosition
    identity: tuple[message, content: string, prompt, summary: bool]
    followLatest: bool

  proc captureViewport(self: ChatHistoryView): ChatViewportAnchor =
    result.position.itemIndex = -1
    result.followLatest = self.revealLatest or self.atLatest()
    if self.list != nil:
      result.position = self.list.getViewportPosition()
      if result.position.itemIndex >= 0 and result.position.itemIndex < self.rows.len:
        result.identity = self.rowIdentity(result.position.itemIndex)

  proc rebuildRows(self: ChatHistoryView, anchor: ChatViewportAnchor) =
    prof("chatHistory.rebuildRows")
    self.collectRows()
    var activeExpansion = initTable[tuple[message, content: string], bool]()
    var activeDrafts = initTable[tuple[message, content: string], string]()
    var activeFormDrafts = initTable[tuple[message, content: string], ChatFormDraft]()
    for message in self.messages & self.connectionInteractions:
      for content in message.blocks:
        let key = (message.id, content.id)
        let rawKey = (message.id, content.id & "#raw")
        if self.expanded.hasKey(key):
          activeExpansion[key] = self.expanded[key]
        if self.expanded.hasKey(rawKey):
          activeExpansion[rawKey] = self.expanded[rawKey]
        if self.interactionDrafts.hasKey(key):
          activeDrafts[key] = self.interactionDrafts[key]
        if self.formDrafts.hasKey(key) and content.isForm:
          activeFormDrafts[key] = self.formDrafts[key]
    self.expanded = activeExpansion
    self.interactionDrafts = activeDrafts
    self.formDrafts = activeFormDrafts
    if self.list != nil:
      self.list.clearMeasuredHeights()
      var target = min(max(anchor.position.itemIndex, 0), max(0, self.rows.high))
      var pixelOffset = anchor.position.pixelOffset
      if anchor.identity.message.len > 0:
        var found = false
        for index in 0 ..< self.rows.len:
          if self.rowIdentity(index) == anchor.identity:
            target = index
            found = true
            break
        if not found:
          for runIndex, run in self.thinkingRuns:
            for step in run.steps:
              let message = self.messages[step.message]
              if message.id == anchor.identity.message and
                  message.blocks[step.content].id == anchor.identity.content:
                for index, row in self.rows:
                  if row.content == -2 and row.run == runIndex:
                    target = index
                    pixelOffset = 0
                    break
      self.list.setViewportPosition(target, pixelOffset)
    self.revealLatest = anchor.followLatest
    self.markDirty()

  proc findMessage(self: ChatHistoryView, messageId: string): int =
    prof("chatHistory.findMessage")
    for index, message in self.messages:
      if message.id == messageId:
        return index
    -1

  var gChatImageBytes: int

  proc beUint(data: string, offset, count: int): int =
    for i in 0 ..< count:
      result = (result shl 8) or data[offset + i].ord

  proc leUint(data: string, offset, count: int): int =
    for i in countdown(count - 1, 0):
      result = (result shl 8) or data[offset + i].ord

  proc probeImage(data: string): tuple[mime: string, width, height: int] =
    ## Reads the dimensions from the header of PNG, JPEG, GIF and BMP data only.
    if data.len >= 24 and data.startsWith("\x89PNG\r\n\x1a\n") and data[12 .. 15] == "IHDR":
      return ("image/png", data.beUint(16, 4), data.beUint(20, 4))
    if data.len >= 10 and (data.startsWith("GIF87a") or data.startsWith("GIF89a")):
      return ("image/gif", data.leUint(6, 2), data.leUint(8, 2))
    if data.len >= 26 and data.startsWith("BM"):
      let height = data.leUint(22, 4)
      return ("image/bmp", data.leUint(18, 4), if height > 0x7fffffff: int(0x100000000'i64 - height.int64) else: height)
    if data.len >= 4 and data.startsWith("\xFF\xD8"):
      var i = 2
      while i + 9 < data.len:
        if data[i] != '\xFF':
          break
        let marker = data[i + 1].ord
        if marker == 0xFF:
          inc i
        elif marker in 0xC0 .. 0xCF and marker notin [0xC4, 0xC8, 0xCC]:
          return ("image/jpeg", data.beUint(i + 7, 2), data.beUint(i + 5, 2))
        elif marker in 0xD0 .. 0xD9 or marker == 0x01:
          i += 2
        else:
          i += 2 + data.beUint(i + 2, 2)

  proc chatImageCreate(mimeType, base64Data: string): ChatImage =
    result = ChatImage(mimeType: mimeType.toLowerAscii(), state: ImageFailed)
    if base64Data.len == 0:
      result.error = "no image data"
      return
    if base64Data.len > MaxChatImageEncodedBytes div 3 * 4 + 8:
      result.error = "image is larger than " & $(MaxChatImageEncodedBytes div (1024 * 1024)) & " MB"
      return
    var bytes: string
    try:
      bytes = decode(base64Data)
    except ValueError:
      result.error = "invalid base64 data"
      return
    let probe = probeImage(bytes)
    if probe.mime.len == 0:
      result.error = "unsupported image format (PNG, JPEG, GIF and BMP are supported)"
      return
    if result.mimeType == "image/jpg":
      result.mimeType = "image/jpeg"
    if result.mimeType != probe.mime:
      result.error = "image data does not match " & mimeType
      return
    if probe.width <= 0 or probe.height <= 0 or probe.width > MaxChatImageDimension or
        probe.height > MaxChatImageDimension or probe.width * probe.height > MaxChatImagePixels:
      result.error = "image dimensions " & $probe.width & "x" & $probe.height & " are not supported"
      return
    let cost = bytes.len + probe.width * probe.height * 4
    if gChatImageBytes + cost > MaxChatImageBudgetBytes:
      result.error = "image memory budget exhausted"
      return
    gChatImageBytes += cost
    result.data = move(bytes)
    result.state = ImagePending
    result.width = probe.width
    result.height = probe.height
    result.accounted = cost

  proc chatImageRelease(image: var ChatImageObj) =
    gChatImageBytes -= image.accounted
    image.accounted = 0
    if image.image.uint64 != 0:
      let service = getService(PlatformService)
      if service.isSome and service.get.platform != nil:
        service.get.platform.destroyImage(image.image)
      image.image = UiImageId(0)

  proc chatImageLoad(image: ChatImage) =
    if image == nil or image.state != ImagePending:
      return
    let service = getService(PlatformService)
    if service.isNone or service.get.platform == nil:
      return
    let platform = service.get.platform
    if platform.backend != Backend.Gui or platform.loadImageImpl == nil:
      return
    let loaded = platform.loadImage(image.data)
    if loaded.image.uint64 == 0:
      image.state = ImageFailed
      image.error = "the image could not be decoded"
    elif loaded.width <= 0 or loaded.height <= 0 or loaded.width > MaxChatImageDimension or
        loaded.height > MaxChatImageDimension or loaded.width * loaded.height > MaxChatImagePixels:
      platform.destroyImage(loaded.image)
      image.state = ImageFailed
      image.error = "decoded image dimensions are not supported"
    else:
      image.image = loaded.image
      image.width = loaded.width
      image.height = loaded.height
      image.state = ImageLoaded
      let cost = loaded.width * loaded.height * 4
      gChatImageBytes += cost - image.accounted
      image.accounted = cost
    image.data = ""
    if image.state == ImageFailed:
      gChatImageBytes -= image.accounted
      image.accounted = 0

  proc chatImageRetainedBytes(): int =
    gChatImageBytes

  proc findBlock(message: ChatMessage, blockId: string): int =
    prof("chatHistory.findBlock")
    for index, content in message.blocks:
      if content.id == blockId:
        return index
    -1

  proc chatHistorySetMessages(self: ChatHistoryView, messages: seq[ChatMessage]) =
    prof("chatHistory.setMessages")
    clearMarkdownStreams(self.id2)
    self.messages = messages
    for index in 0 ..< self.messages.len:
      self.normalizeMessage(self.messages[index], index)
    self.rows.setLen(0)
    self.expanded.clear()
    self.stepTimings.clear()
    self.runTimings.clear()
    self.expandedRuns.clear()
    self.thinkingRuns.setLen(0)
    var interactionDrafts = initTable[tuple[message, content: string], string]()
    var formDrafts = initTable[tuple[message, content: string], ChatFormDraft]()
    for message in self.connectionInteractions:
      for content in message.blocks:
        let key = (message.id, content.id)
        if self.interactionDrafts.hasKey(key):
          interactionDrafts[key] = self.interactionDrafts[key]
        if self.formDrafts.hasKey(key):
          formDrafts[key] = self.formDrafts[key]
    self.interactionDrafts = interactionDrafts
    self.formDrafts = formDrafts
    self.selectedOverlay = ("", "")
    self.selectedOverlayIndex = 0
    self.restoreViewport = false
    self.collectRows()
    if self.list != nil:
      self.list.clearMeasuredHeights()
      self.list.scrollByY(0)
      self.list.setViewportPosition(0, 0)
    self.revealLatest = true
    self.markDirty()

  proc chatHistorySetConnectionInteractions(self: ChatHistoryView, messages: seq[ChatMessage]) =
    for message in self.connectionInteractions:
      var retained = false
      for replacement in messages:
        if replacement.id == message.id:
          retained = true
          break
      if not retained:
        for content in message.blocks:
          self.interactionDrafts.del((message.id, content.id))
          self.formDrafts.del((message.id, content.id))
    self.connectionInteractions = messages
    self.markDirty()

  proc chatHistorySyncMessages(self: ChatHistoryView, messages: seq[ChatMessage]) =
    prof("chatHistory.syncMessages")
    let anchor = self.captureViewport()
    self.messages = messages
    for index in 0 ..< self.messages.len:
      self.normalizeMessage(self.messages[index], index)
    self.rebuildRows(anchor)

  proc chatHistoryAppendMessage(self: ChatHistoryView, message: ChatMessage) =
    prof("chatHistory.appendMessage")
    let anchor = self.captureViewport()
    var message = message
    self.normalizeMessage(message)
    self.messages.add message
    self.rebuildRows(anchor)

  proc chatHistoryInsertMessage(self: ChatHistoryView, message: ChatMessage,
      beforeId: string): bool =
    prof("chatHistory.insertMessage")
    var index = self.messages.len
    if beforeId.len > 0:
      index = self.findMessage(beforeId)
      if index < 0:
        log lvlError, "Cannot insert chat message before unknown ID: ", beforeId
        return false
    var message = message
    self.normalizeMessage(message)
    let anchor = self.captureViewport()
    self.messages.insert(message, index)
    self.rebuildRows(anchor)
    true

  proc chatHistoryUpdateMessage(self: ChatHistoryView, messageId: string,
      message: ChatMessage): bool =
    prof("chatHistory.updateMessage")
    let index = self.findMessage(messageId)
    if index < 0:
      log lvlError, "Cannot update unknown chat message ID: ", messageId
      return false
    var updated = message
    updated.id = messageId
    self.normalizeMessage(updated, index)
    let anchor = self.captureViewport()
    self.messages[index] = updated
    self.rebuildRows(anchor)
    true

  proc chatHistoryRemoveMessage(self: ChatHistoryView, messageId: string): bool =
    prof("chatHistory.removeMessage")
    let index = self.findMessage(messageId)
    if index < 0:
      log lvlError, "Cannot remove unknown chat message ID: ", messageId
      return false
    let anchor = self.captureViewport()
    clearMarkdownStreams(self.id2, messageId)
    self.messages.delete(index)
    self.rebuildRows(anchor)
    true

  proc chatHistoryInsertBlock(self: ChatHistoryView, messageId: string,
      content: ChatBlock, beforeId: string): bool =
    prof("chatHistory.insertBlock")
    let messageIndex = self.findMessage(messageId)
    if messageIndex < 0:
      log lvlError, "Cannot insert block into unknown chat message ID: ", messageId
      return false
    var blockIndex = self.messages[messageIndex].blocks.len
    if beforeId.len > 0:
      blockIndex = self.messages[messageIndex].findBlock(beforeId)
      if blockIndex < 0:
        log lvlError, "Cannot insert chat block before unknown ID: ", beforeId
        return false
    var inserted = content
    var temporary = ChatMessage(blocks: @[inserted])
    self.normalizeMessage(temporary)
    inserted = temporary.blocks[0]
    for existing in self.messages[messageIndex].blocks:
      if existing.id == inserted.id:
        log lvlError, "Duplicate chat block ID in message ", messageId, ": ", inserted.id
        inserted.id = self.newContentId("block-")
        break
    let anchor = self.captureViewport()
    self.messages[messageIndex].blocks.insert(inserted, blockIndex)
    self.rebuildRows(anchor)
    true

  proc chatHistoryUpdateBlock(self: ChatHistoryView, messageId, blockId: string,
      content: ChatBlock): bool =
    prof("chatHistory.updateBlock")
    let messageIndex = self.findMessage(messageId)
    if messageIndex < 0:
      log lvlError, "Cannot update block in unknown chat message ID: ", messageId
      return false
    let blockIndex = self.messages[messageIndex].findBlock(blockId)
    if blockIndex < 0:
      log lvlError, "Cannot update unknown chat block ID: ", blockId
      return false
    var updated = content
    updated.id = blockId
    let anchor = self.captureViewport()
    self.messages[messageIndex].blocks[blockIndex] = updated
    self.rebuildRows(anchor)
    true

  proc chatHistoryRemoveBlock(self: ChatHistoryView, messageId, blockId: string): bool =
    prof("chatHistory.removeBlock")
    let messageIndex = self.findMessage(messageId)
    if messageIndex < 0:
      log lvlError, "Cannot remove block from unknown chat message ID: ", messageId
      return false
    let blockIndex = self.messages[messageIndex].findBlock(blockId)
    if blockIndex < 0:
      log lvlError, "Cannot remove unknown chat block ID: ", blockId
      return false
    let anchor = self.captureViewport()
    clearMarkdownStreams(self.id2, messageId, blockId)
    self.messages[messageIndex].blocks.delete(blockIndex)
    self.rebuildRows(anchor)
    true

  proc chatHistorySetSessions(self: ChatHistoryView,
      sessions: seq[ChatSessionEntry], loading: bool,
      errors: seq[ChatSessionSourceError], hasMore: bool) =
    self.sessions = sessions
    self.sessionsLoading = loading
    self.sessionErrors = errors
    self.sessionsHaveMore = hasMore
    self.sessionTreeDirty = true
    self.markDirty()

  proc chatHistorySetPresentationStatus(self: ChatHistoryView,
      status: ChatPresentationStatus, message: string) =
    self.presentationStatus = status
    self.statusMessage = message
    self.markDirty()

  proc chatHistorySetCancelAvailable(self: ChatHistoryView, available: bool) =
    self.cancelAvailable = available
    self.markDirty()

  proc chatHistorySetActivity(self: ChatHistoryView, activity: ChatActivity) =
    if self.activity == activity:
      return
    let anchor = self.captureViewport()
    self.activity = activity
    self.rebuildRows(anchor)

  proc chatHistorySetUsage(self: ChatHistoryView, usage: ChatUsage) =
    if self.usage == usage:
      return
    self.usage = usage
    self.markDirty()

  proc chatHistorySetCommands(self: ChatHistoryView, commands: seq[ChatCommand]) =
    inc self.commandEpoch
    if self.commands == commands:
      return
    self.commands = commands
    self.commandSelection = 0
    self.commandDismissed = false
    self.commandFollowSelection = true
    self.markDirty()

  proc chatHistoryShowSessionList(self: ChatHistoryView) =
    self.showSessions = true
    self.markDirty()

  proc chatHistoryShowConversation(self: ChatHistoryView) =
    self.showSessions = false
    self.newSessionProvider = ""
    self.creatingSession = false
    self.newSessionError = ""
    self.markDirty()

  proc chatHistorySetSessionProviders(self: ChatHistoryView,
      providers: seq[ChatSessionProvider], defaultLocation: string) =
    self.sessionProviders = providers
    self.sessionTreeDirty = true
    if self.newSessionProvider.len > 0 and not self.creatingSession:
      var found = false
      for provider in providers:
        if provider.id == self.newSessionProvider and provider.connected and provider.canCreate:
          found = true
          break
      if not found:
        self.newSessionProvider = ""
        self.newSessionError = ""
    if self.newSessionLocation.len == 0:
      self.newSessionLocation = defaultLocation
    self.markDirty()

  proc chatHistorySetSessionCreationStatus(self: ChatHistoryView, creating: bool, error: string) =
    self.creatingSession = creating
    self.newSessionError = error
    self.markDirty()

  proc cancelSessionCreation(self: ChatHistoryView) =
    if self.creatingSession:
      self.sessionCreationNotice = "The session may still be created. Refresh the list before retrying."
      self.sessionTreeDirty = true
    if self.onSessionCreateCancelled != nil:
      self.onSessionCreateCancelled(self)
    self.newSessionProvider = ""
    self.creatingSession = false
    self.newSessionError = ""
    self.markDirty()

  proc requestInteractionResponse(self: ChatHistoryView, messageId, blockId: string,
      response: ChatInteractionResponse) =
    for message in self.connectionInteractions:
      if message.id == messageId:
        for content in message.blocks:
          if content.id == blockId:
            if self.onConnectionInteractionResponded == nil:
              log lvlError, "Cannot respond to connection interaction without a provider callback"
            else:
              self.onConnectionInteractionResponded(self, messageId, blockId, response)
            return
    if self.onInteractionResponded == nil:
      log lvlError, "Cannot respond to chat interaction without a provider callback"
      return
    self.onInteractionResponded(self, messageId, blockId, response)

  proc chatText(b: var UiBuilder, value: string,
      style = UiStyleIndexDefaultText, bold = false, mono = false) =
    b.node:
      discard b.fillX().fitY().textStyleIndex(int(style)).wrapText()
      if bold:
        discard b.textFlags({UiTextFlag.Bold})
      if mono:
        let monoStyle = b.themeTextStyle(UiStyleIndexDefaultMono)
        discard b.fontId(monoStyle.fontId).fontSize(monoStyle.fontSize)
      discard b.text(value)

  proc renderImage(b: var UiBuilder, content: ChatBlock) =
    if b.backendType == UiBackendType.Terminal:
      b.chatText("[Image: " & content.text & "]", UiStyleIndexMutedText)
      return
    var texture = content.image
    var imageWidth = content.imageWidth
    var imageHeight = content.imageHeight
    if content.owned != nil:
      content.owned.load()
      texture = content.owned.image
      imageWidth = content.owned.width.float32
      imageHeight = content.owned.height.float32
      if content.owned.state == ImageFailed:
        b.chatText("[Image unavailable: " & content.owned.error & "]", UiStyleIndexErrorText)
        b.chatText(content.text, UiStyleIndexMutedText)
        return
    let style = b.nodeStyle(b.currentNode)
    let available = max(1.0'f32, b.currentNode.size.x - style.paddingX * 2)
    if imageWidth <= 0 or imageHeight <= 0:
      b.chatText("Image unavailable: invalid dimensions", UiStyleIndexErrorText)
      return
    let w = min(available, imageWidth)
    let h = w * imageHeight / imageWidth
    b.node:
      if texture.uint64 != 0:
        discard b.size(w, h)
        var commands = b.frame.arena[].allocArray(1, UiRenderCommand)
        commands[0] = UiRenderCommand(
          kind: CmdImage, imageId: texture,
          size: nuiMath.vec2(w, h), uv1: nuiMath.vec2(1, 1),
          color: rgba(1, 1, 1, 1), premultipliedAlpha: content.premultipliedAlpha,
          samplerMode: TextureSamplerMode.Linear)
        discard b.customRenderCommands(commands)
      elif content.svgSource.len > 0 and b.svg(content.svgSource, w, h,
          b.themeTextStyle(UiStyleIndexInfoText).textColor):
        discard
      else:
        discard b.fillX().fitY().wrapText().textStyleIndex(int(UiStyleIndexMutedText))
          .text("[Image unavailable: " & content.text & "]")
    b.chatText(content.text, UiStyleIndexMutedText)

  proc thumbnailKey(item: ChatPromptBlock): string =
    item.path & "\0" & item.name & "\0" & $item.sizeBytes

  proc renderAttachmentThumbnail(self: ChatHistoryView, b: var UiBuilder,
      item: ChatPromptBlock) =
    const ThumbSize = 64.0'f32
    let key = item.thumbnailKey
    var thumb = self.thumbnails.getOrDefault(key)
    if thumb == nil:
      thumb = newChatImage(item.mimeType, encode(item.data))
      self.thumbnails[key] = thumb
    thumb.load()
    b.node("chat-attachment-thumb"):
      if thumb.state == ImageLoaded and thumb.image.uint64 != 0 and
          thumb.width > 0 and thumb.height > 0:
        let scale = min(ThumbSize / thumb.width.float32, ThumbSize / thumb.height.float32)
        let w = max(1.0'f32, thumb.width.float32 * scale)
        let h = max(1.0'f32, thumb.height.float32 * scale)
        discard b.size(w, h).flex(0, 0)
        var commands = b.frame.arena[].allocArray(1, UiRenderCommand)
        commands[0] = UiRenderCommand(
          kind: CmdImage, imageId: thumb.image,
          size: nuiMath.vec2(w, h), uv1: nuiMath.vec2(1, 1), color: rgba(1, 1, 1, 1),
          samplerMode: TextureSamplerMode.Linear)
        discard b.customRenderCommands(commands)
      else:
        discard b.size(ThumbSize, ThumbSize).flex(0, 0).fillBackground()
          .styleIndex(UiStyleIndexHeader)

  proc formDraft(self: ChatHistoryView, messageId: string, content: ChatBlock): ChatFormDraft =
    let key = (messageId, content.id)
    if self.formDrafts.hasKey(key):
      return self.formDrafts[key]
    result = ChatFormDraft()
    for field in content.formFields:
      var state = ChatFormFieldDraft(included: field.required or field.defaultValue != nil,
        value: field.defaultValue)
      if field.defaultValue != nil:
        if field.defaultValue.kind == JsonNodeKind.JString:
          state.text = field.defaultValue.getStr()
        elif field.defaultValue.kind in {JsonNodeKind.JInt, JsonNodeKind.JFloat}:
          state.text = $field.defaultValue
      elif field.kind == FormMultiSelect:
        state.value = newJArray()
      result.fields[field.id] = state
    self.formDrafts[key] = result

  proc formValues(content: ChatBlock, draft: ChatFormDraft): JsonNode =
    result = newJObject()
    for field in content.formFields:
      let state = draft.fields.getOrDefault(field.id)
      if not state.included:
        continue
      case field.kind
      of FormText:
        result[field.id] = %state.text
      of FormInteger:
        try:
          result[field.id] = %parseBiggestInt(state.text)
        except ValueError:
          result[field.id] = %state.text
      of FormNumber:
        try:
          let number = parseFloat(state.text)
          if classify(number) in {fcNan, fcInf, fcNegInf}:
            result[field.id] = %state.text
          else:
            result[field.id] = %number
        except ValueError:
          result[field.id] = %state.text
      else:
        if state.value != nil:
          result[field.id] = state.value

  proc renderForm(self: ChatHistoryView, b: var UiBuilder,
      messageId: string, content: ChatBlock) =
    let draft = self.formDraft(messageId, content)
    b.chatText("Do not enter passwords, tokens, or other credentials.", UiStyleIndexMutedText)
    for field in content.formFields:
      b.pushId(field.id)
      var state = draft.fields.getOrDefault(field.id)
      let label = (if field.label.len > 0: field.label else: field.id) &
        (if field.required: " *" else: "")
      b.chatText(label, bold = true)
      if field.description.len > 0:
        b.chatText(field.description, UiStyleIndexMutedText)
      if not field.required:
        if b.checkbox("Include " & label, state.included):
          draft.errors.setLen(0)
      if state.included:
        case field.kind
        of FormText, FormNumber, FormInteger:
          let before = state.text
          let fieldIndex = b.nodes.len
          discard b.textField(state.text, label)
          self.interactionInputNodes.add b.nodes[fieldIndex].id
          if before != state.text:
            draft.errors.setLen(0)
        of FormBoolean:
          for answer in [true, false]:
            let selected = state.value != nil and state.value.kind == JsonNodeKind.JBool and
              state.value.getBool() == answer
            let title = (if selected: "[x] " else: "[ ] ") & (if answer: "Yes" else: "No")
            if b.button(title):
              state.value = %answer
              draft.errors.setLen(0)
        of FormSelect, FormMultiSelect:
          for choice in field.choices:
            var selected = false
            if state.value != nil:
              if field.kind == FormSelect and state.value.kind == JsonNodeKind.JString:
                selected = state.value.getStr() == choice.id
              elif field.kind == FormMultiSelect and state.value.kind == JsonNodeKind.JArray:
                for item in state.value:
                  if item.kind == JsonNodeKind.JString and item.getStr() == choice.id:
                    selected = true
                    break
            b.pushId(choice.id)
            if b.button((if selected: "[x] " else: "[ ] ") & choice.label):
              if field.kind == FormSelect:
                state.value = %choice.id
              else:
                var values = newJArray()
                if state.value != nil and state.value.kind == JsonNodeKind.JArray:
                  for item in state.value:
                    if item.kind == JsonNodeKind.JString and item.getStr() != choice.id:
                      values.add item
                if not selected:
                  values.add %choice.id
                state.value = values
              draft.errors.setLen(0)
            if choice.description.len > 0:
              b.chatText(choice.description, UiStyleIndexMutedText)
            b.popId()
      draft.fields[field.id] = state
      for error in draft.errors:
        if error.fieldId == field.id:
          b.chatText(error.message, UiStyleIndexErrorText)
      b.popId()

  proc renderInteractionActions(self: ChatHistoryView, b: var UiBuilder,
      messageId: string, content: ChatBlock) =
    b.node("chat-interaction-actions"):
      discard b.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow)
        .flexWrap(FlexWrap).backendGap(4, 0)
      if self.onInteractionResponded == nil and self.onConnectionInteractionResponded == nil:
        b.chatText("No interaction handler is attached.", UiStyleIndexMutedText)
        for choice in content.choices:
          b.chatText(choice.label, UiStyleIndexMutedText)
        if content.allowFreeform:
          b.chatText("Free-form response is available.", UiStyleIndexMutedText)
        if content.allowReject:
          b.chatText("Rejection is available.", UiStyleIndexMutedText)
        if content.allowCancel:
          b.chatText("Cancellation is available.", UiStyleIndexMutedText)
      else:
        if content.isForm and b.button("Submit"):
          let draft = self.formDraft(messageId, content)
          let values = content.formValues(draft)
          draft.errors = validateChatForm(content.formFields, values)
          if draft.errors.len == 0:
            let blockId = content.id
            let response = ChatInteractionResponse(formValues: values)
            b.enqueueNextFrame(proc() =
              self.requestInteractionResponse(messageId, blockId, response))
          else:
            self.markDirty()
        for index, choice in content.choices:
          b.pushId(index.uint64)
          if b.button(choice.label):
            let blockId = content.id
            let response = ChatInteractionResponse(choiceId: choice.id)
            b.enqueueNextFrame(proc() =
              self.requestInteractionResponse(messageId, blockId, response))
          b.popId()
        if content.allowFreeform:
          let key = (messageId, content.id)
          var answer = self.interactionDrafts.getOrDefault(key)
          let fieldIndex = b.nodes.len
          let submitted = b.textField(answer, "Your answer...")
          self.interactionInputNodes.add b.nodes[fieldIndex].id
          self.interactionDrafts[key] = answer
          if (b.button("Submit answer") or submitted) and answer.strip.len > 0:
            let blockId = content.id
            let response = ChatInteractionResponse(freeform: answer)
            b.enqueueNextFrame(proc() =
              self.requestInteractionResponse(messageId, blockId, response))
        if content.allowReject and b.button(if content.isForm: "Decline" else: "Reject"):
          let blockId = content.id
          let response = ChatInteractionResponse(rejected: true)
          b.enqueueNextFrame(proc() =
            self.requestInteractionResponse(messageId, blockId, response))
        if content.allowCancel and b.button("Cancel request"):
          let blockId = content.id
          let response = ChatInteractionResponse(cancelled: true)
          b.enqueueNextFrame(proc() =
            self.requestInteractionResponse(messageId, blockId, response))

  proc overlayInteractions(self: ChatHistoryView): seq[tuple[message, content: string]] =
    let messages = if self.showSessions: self.connectionInteractions
      else: self.messages & self.connectionInteractions
    for message in messages:
      for content in message.blocks:
        if content.kind == Interaction and content.overlay:
          result.add (message.id, content.id)

  proc notifyNewInteractions(self: ChatHistoryView) =
    ## Asks the platform to draw attention to the window when an interaction newly appears.
    var current = initHashSet[tuple[message, content: string]]()
    var isNew = false
    for key in self.overlayInteractions():
      current.incl key
      if key notin self.notifiedOverlays:
        isNew = true
    self.notifiedOverlays = current
    if isNew:
      let platform = getService(PlatformService)
      if platform.isSome and platform.get.platform != nil:
        platform.get.platform.requestAttention()

  proc selectedOverlayPosition(self: ChatHistoryView,
      interactions: seq[tuple[message, content: string]]): int =
    if interactions.len == 0:
      self.selectedOverlay = ("", "")
      self.selectedOverlayIndex = 0
      return -1
    result = min(self.selectedOverlayIndex, interactions.high)
    for index, key in interactions:
      if key == self.selectedOverlay:
        result = index
        break
    self.selectedOverlayIndex = result
    self.selectedOverlay = interactions[result]

  proc cycleOverlay(self: ChatHistoryView, direction: int) =
    let interactions = self.overlayInteractions()
    let current = self.selectedOverlayPosition(interactions)
    if current < 0:
      return
    let next = (current + direction + interactions.len) mod interactions.len
    self.selectedOverlayIndex = next
    self.selectedOverlay = interactions[next]
    self.markDirty()

  proc renderInteraction(self: ChatHistoryView, b: var UiBuilder,
      messageId: string, content: ChatBlock, pinned = false,
      overlayIndex = 0, overlayCount = 1) =
    b.node("chat-interaction"):
      discard b.fillX().fillBackground().styleIndex(UiStyleIndexHeader)
        .backendPadding(4, 0).backendGap(4, 0)
        .flexLayout().flexDirection(FlexDirectionColumn)
      if pinned:
        discard b.fillY()
      else:
        discard b.fitY()
      b.node("chat-interaction-header"):
        discard b.fillX().fitY().flex(0, 0)
        if pinned and overlayCount > 1:
          discard b.flexLayout().flexDirection(FlexDirectionRow)
            .alignItems(FlexAlignCenter).backendGap(4, 0)
          b.node:
            discard b.fitY().flex(1, 1, 0)
            b.chatText(if content.title.len > 0: content.title else: "Request",
              UiStyleIndexHeadingText, bold = true)
          let previousIndex = b.nodes.len
          if b.button("<"):
            b.enqueueNextFrame(proc() = self.cycleOverlay(-1))
          b.withParent(previousIndex):
            discard b.semanticLabel("Previous request")
          b.node:
            discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText))
              .text($(overlayIndex + 1) & "/" & $overlayCount)
          let nextIndex = b.nodes.len
          if b.button(">"):
            b.enqueueNextFrame(proc() = self.cycleOverlay(1))
          b.withParent(nextIndex):
            discard b.semanticLabel("Next request")
        else:
          discard b.textStyleIndex(int(UiStyleIndexHeadingText)).wrapText()
            .textFlags({UiTextFlag.Bold})
            .text(if content.title.len > 0: content.title else: "Request")
      b.node("chat-interaction-details"):
        discard b.fillX()
        if pinned:
          discard b.fillY().flex(1, 1, 0).minHeight(0).maskChildren()
          b.scrollBox:
            discard b.fillX().fitY()
            b.layoutVertical("chat-interaction-content"):
              discard b.fillX().fitY().backendGap(4, 0)
              b.chatText(content.text)
              if content.isForm:
                self.renderForm(b, messageId, content)
        else:
          discard b.fitY().flex(0, 0)
          b.layoutVertical("chat-interaction-content"):
            discard b.fillX().fitY().backendGap(4, 0)
            b.chatText(content.text)
            if content.isForm:
              self.renderForm(b, messageId, content)
      b.node:
        discard b.fillX().fitY().flex(0, 0)
        self.renderInteractionActions(b, messageId, content)

  proc buildChatChevron(b: var UiBuilder, nodeIndex, expanded: int) =
    let arena = b.frame.arena
    if arena == nil or nodeIndex < 0 or nodeIndex >= b.frame.nodes.len:
      return
    let node = b.frame.nodes[nodeIndex].addr
    let inset = 2.0'f32
    let size = nuiMath.vec2(node.size.x - inset * 2, node.size.y - inset * 2)
    if size.x <= 0 or size.y <= 0:
      return
    let style = b.nodeStyle(node)
    let origin = nuiMath.vec2(inset - style.paddingX, inset - style.paddingY)
    let direction = if expanded != 0: nuiMath.vec2(0, 1) else: nuiMath.vec2(1, 0)
    let color = b.nodeText(node).textColor
    let (vertices, count) = buildChevronVertices(arena, origin, size, direction, color,
      antialiasMeshWidth = b.antialiasMeshWidth)
    if vertices == nil or count == 0:
      return
    var commands = arena[].allocEmptyArray(1, UiRenderCommand)
    commands.add UiRenderCommand(kind: CmdRawVertices, vertexData: vertices,
      vertexCount: count.int32, vertexCoordinatesLocal: true, color: color)
    b.withParent(nodeIndex):
      discard b.customRenderCommands(commands)

  proc elapsedLabel(timing: ChatStepTiming, now: float64): string =
    if timing.startedAt <= 0:
      return "--"
    let seconds = int(max(0.0, (if timing.finishedAt > 0: timing.finishedAt else: now) -
      timing.startedAt))
    if seconds >= 60: $(seconds div 60) & "m " & $(seconds mod 60) & "s"
    else: $seconds & "s"

  proc updateTimer(self: ChatHistoryView, now: float64) =
    let second = now.int64
    if self.activity == ChatActivityActive and second != self.lastTimerSecond:
      self.lastTimerSecond = second
      self.markDirty()

  const
    SvgOpen = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\">"
    SvgStroke = "<path fill=\"none\" stroke=\"white\" stroke-width=\"2\" " &
      "stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\""

  proc stepIconSvg(kind: ChatStepKind): string =
    case kind
    of StepKindNone: ""
    of StepRead:
      SvgOpen & SvgStroke & "M6 3 H14 L19 8 V21 H6 Z M14 3 V8 H19 M9 13 H16 M9 17 H16\"/></svg>"
    of StepEdit:
      SvgOpen & SvgStroke & "M4 20 L5 15 L16 4 L20 8 L9 19 Z M13 7 L17 11\"/></svg>"
    of StepDelete:
      SvgOpen & SvgStroke & "M5 7 H19 M9 7 V4 H15 V7 M7 7 L8 20 H16 L17 7\"/></svg>"
    of StepMove:
      SvgOpen & SvgStroke & "M4 12 H20 M13 5 L20 12 L13 19\"/></svg>"
    of StepSearch:
      SvgOpen & "<circle cx=\"10\" cy=\"10\" r=\"6\" fill=\"none\" stroke=\"white\" " &
        "stroke-width=\"2\"/>" & SvgStroke & "M15 15 L20 20\"/></svg>"
    of StepExecute:
      SvgOpen & SvgStroke & "M4 6 L10 12 L4 18 M12 19 H20\"/></svg>"
    of StepFetch:
      SvgOpen & SvgStroke & "M12 4 V15 M7 10 L12 15 L17 10 M5 20 H19\"/></svg>"
    of StepThink:
      SvgOpen & "<circle cx=\"5\" cy=\"12\" r=\"2\" fill=\"white\"/>" &
        "<circle cx=\"12\" cy=\"12\" r=\"2\" fill=\"white\"/>" &
        "<circle cx=\"19\" cy=\"12\" r=\"2\" fill=\"white\"/></svg>"
    of StepSwitchMode:
      SvgOpen & SvgStroke & "M4 8 H20 M16 4 L20 8 L16 12 M20 16 H4 M8 12 L4 16 L8 20\"/></svg>"
    of StepPlan:
      SvgOpen & SvgStroke & "M9 6 H20 M9 12 H20 M9 18 H20 M4 6 H5 M4 12 H5 M4 18 H5\"/></svg>"
    of StepOther:
      SvgOpen & "<circle cx=\"12\" cy=\"12\" r=\"4\" fill=\"white\"/></svg>"

  proc stepIconFallback(kind: ChatStepKind): string =
    case kind
    of StepKindNone: ""
    of StepRead: "▤"
    of StepEdit: "✎"
    of StepDelete: "✕"
    of StepMove: "→"
    of StepSearch: "?"
    of StepExecute: ">"
    of StepFetch: "↓"
    of StepThink: "…"
    of StepSwitchMode: "⇄"
    of StepPlan: "≡"
    of StepOther: "•"

  proc chatDisclosure(b: var UiBuilder, label: string, expanded: var bool,
      thinking = false, status = StepUnknown, elapsed = "", icon = StepKindNone) =
    b.layoutHorizontal:
      discard b.fillX().fitY().backendGap(4, 1).noChildHover()
        .flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
        .alignContent(FlexContentStart)
        .focusable({FocusTabStop, FocusActivatable}).semanticRole(SemanticButton)
        .semanticState(if expanded: {SemanticExpanded} else: {SemanticCollapsed})
      let id = b.currentNode.id
      let highlighted = expanded or b.wasHovered(includeChildren = true)
      let titleStyle = if thinking: UiStyleIndexDefaultText else: UiStyleIndexMutedText
      var titleColor = b.themeTextStyle(titleStyle).textColor
      if thinking and not highlighted:
        titleColor.a *= 0.65'f32
      if status != StepUnknown:
        let colorStyle = case status
          of StepPending: UiStyleIndexTerminalAnsiBlueText
          of StepCompleted: UiStyleIndexTerminalAnsiGreenText
          of StepFailed: UiStyleIndexTerminalAnsiRedText
          of StepUnknown: UiStyleIndexDefaultText
        b.node:
          b.debugName("chat-step-status")
          discard b.semanticHidden()
          if b.backendType == UiBackendType.Terminal:
            discard b.size(1, 1).flex(0, 0).textStyleIndex(int(colorStyle)).text("●")
          else:
            discard b.size(6, 6).flex(0, 0).fillBackground().cornerRadius(3)
              .backgroundColor(b.themeTextStyle(colorStyle).textColor)
      b.node:
        b.debugName("chat-disclosure-chevron")
        discard b.semanticHidden().flex(0, 0).textStyleIndex(int(UiStyleIndexDefaultText))
        if thinking:
          discard b.textColor(titleColor)
        if b.backendType == UiBackendType.Terminal:
          discard b.size(1, 1)
            .text(if expanded: "▾" else: "▸")
        else:
          discard b.size(14, 14)
            .deferBuild(buildChatChevron, int(expanded))
      if icon != StepKindNone:
        b.node:
          b.debugName("chat-step-icon")
          discard b.semanticHidden().flex(0, 0).textStyleIndex(int(UiStyleIndexDefaultText))
          if thinking:
            discard b.textColor(titleColor)
          if b.backendType == UiBackendType.Terminal or
              not b.svg(stepIconSvg(icon), 14, 14, titleColor, pixelSnap = true):
            discard b.fit().text(stepIconFallback(icon))
      b.node:
        discard b.fitY().flex(1, 1, 0).textStyleIndex(int(titleStyle)).wrapText()
        if thinking:
          discard b.textColor(titleColor)
        discard b.text(label)
      if elapsed.len > 0:
        b.node:
          discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexDefaultText))
            .textColor(titleColor).text(elapsed)
      if b.wasClicked() or b.wasFocusActivated():
        b.requestFocus()
        expanded = not expanded
      discard b.applySemanticExpanded(id, expanded, activate = true)
      discard b.focusHighlight()

  proc lexicalPath(path: string): string =
    ## Normalizes `.`/`..` segments without touching the file system; empty if it leaves the root.
    var text = path.replace('\\', '/')
    var prefix = ""
    if text.len >= 2 and text[1] == ':' and text[0].isAlphaAscii:
      prefix = text[0 .. 1]
      text = text[2 .. ^1]
    var parts: seq[string]
    for part in text.split('/'):
      case part
      of "", ".":
        discard
      of "..":
        if parts.len == 0:
          return ""
        parts.setLen(parts.high)
      else:
        parts.add part
    prefix & (if text.startsWith("/"): "/" else: "") & parts.join("/")

  proc resolveFilePath*(location, path: string): string =
    ## Resolves an agent supplied path against the session directory. Returns an empty string
    ## for other URI schemes, traversal, or paths outside the session directory.
    if path.len == 0 or location.len == 0 or "://" in path or '\0' in path:
      return ""
    let absolute = path.startsWith("/") or path.startsWith("\\") or
      (path.len >= 3 and path[1] == ':' and path[0].isAlphaAscii and path[2] in {'/', '\\'})
    let root = lexicalPath(location)
    let resolved = lexicalPath(if absolute: path else: location & "/" & path)
    if root.len == 0 or resolved.len == 0:
      return ""
    let prefix = if root.endsWith("/"): root else: root & "/"
    when defined(windows):
      if resolved.toLowerAscii() != root.toLowerAscii() and
          not resolved.toLowerAscii().startsWith(prefix.toLowerAscii()):
        return ""
    else:
      if resolved != root and not resolved.startsWith(prefix):
        return ""
    resolved

  proc fileDisplayName(location, path: string): string =
    let resolved = resolveFilePath(location, path)
    let root = lexicalPath(location)
    if resolved.len > root.len + 1 and root.len > 0:
      return resolved[root.len + 1 .. ^1]
    path

  proc openStepFile(self: ChatHistoryView, file: ChatFileRef) =
    let path = resolveFilePath(self.sessionIdentity.location, file.path)
    if path.len == 0:
      log lvlWarn, "Refusing to open file outside the session directory: ", file.path
      self.chatHistorySetPresentationStatus(self.presentationStatus,
        "Cannot open a file outside the session directory.")
      return
    let layout = getServiceChecked(LayoutService)
    let editor = layout.openFile(path)
    if editor.isNone:
      self.chatHistorySetPresentationStatus(self.presentationStatus, "Could not open " & path)
      return
    if file.line > 0:
      let textEditor = editor.get.getTextEditorComponent()
      if textEditor.isSome:
        let target = point(file.line - 1, 0)
        textEditor.get.setTargetSelection(target...target)
        textEditor.get.centerCursor(target)

  proc renderStepFiles(self: ChatHistoryView, b: var UiBuilder, content: ChatBlock) =
    for index, file in content.files:
      b.pushId("file-" & $index)
      defer: b.popId()
      b.layoutHorizontal:
        b.debugName("chat-file-link")
        discard b.fillX().fitY().backendGap(6).noChildHover()
          .flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
          .alignContent(FlexContentStart)
          .focusable({FocusTabStop, FocusActivatable}).semanticRole(SemanticButton)
          .semanticLabel("Open " & file.path)
        let hovered = b.wasHovered(includeChildren = true)
        var linkColor = b.themeTextStyle(UiStyleIndexInfoText).textColor
        if not hovered:
          linkColor.a *= 0.85'f32
        b.node:
          discard b.fit().flex(0, 1).textStyleIndex(int(UiStyleIndexInfoText))
            .textColor(linkColor)
            .text(fileDisplayName(self.sessionIdentity.location, file.path))
        let change = case file.change
          of FileAdded: "new"
          of FileDeleted: "deleted"
          of FileRenamed: "renamed"
          else: ""
        if change.len > 0:
          b.node:
            discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText)).text(change)
        if file.added >= 0:
          b.node:
            discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexTerminalAnsiGreenText))
              .text("+" & $file.added)
        if file.removed >= 0:
          b.node:
            discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexTerminalAnsiRedText))
              .text("-" & $file.removed)
        if b.wasClicked() or b.wasFocusActivated():
          b.requestFocus()
          let target = file
          b.enqueueNextFrame(proc() = self.openStepFile(target))
        discard b.focusHighlight()

  proc renderSessionLink(self: ChatHistoryView, b: var UiBuilder, content: ChatBlock) =
    b.pushId("session-link")
    defer: b.popId()
    b.layoutHorizontal:
      b.debugName("chat-session-link")
      discard b.fillX().fitY().backendGap(6).noChildHover()
        .flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
        .alignContent(FlexContentStart)
        .focusable({FocusTabStop, FocusActivatable}).semanticRole(SemanticButton)
        .semanticLabel("Open subagent transcript")
      var linkColor = b.themeTextStyle(UiStyleIndexInfoText).textColor
      if not b.wasHovered(includeChildren = true):
        linkColor.a *= 0.85'f32
      b.node:
        discard b.fit().flex(0, 1).textStyleIndex(int(UiStyleIndexInfoText))
          .textColor(linkColor).text("Open subagent transcript")
      if (b.wasClicked() or b.wasFocusActivated()) and self.onOpenSessionRequested != nil:
        b.requestFocus()
        let target = content.sessionLink
        b.enqueueNextFrame(proc() = self.onOpenSessionRequested(self, target))
      discard b.focusHighlight()

  proc renderActiveSubagents(self: ChatHistoryView, b: var UiBuilder) =
    var active: seq[ChatSubagent]
    for agent in self.subagents:
      if agent.state in {SubagentRunning, SubagentRequiresAction}:
        active.add agent
    if active.len == 0:
      return
    b.node("chat-subagents"):
      discard b.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow)
        .flexWrap(FlexWrap).backendGap(10, 2).alignItems(FlexAlignCenter)
        .alignContent(FlexContentStart)
      b.node:
        discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText)).text("Subagents:")
      for index, agent in active:
        b.pushId("subagent-" & $index)
        defer: b.popId()
        b.layoutHorizontal:
          b.debugName("chat-subagent-link")
          discard b.fit().flex(0, 0).noChildHover()
            .focusable({FocusTabStop, FocusActivatable}).semanticRole(SemanticButton)
            .semanticLabel("Open subagent " & agent.title)
          var linkColor = b.themeTextStyle(UiStyleIndexInfoText).textColor
          if not b.wasHovered(includeChildren = true):
            linkColor.a *= 0.85'f32
          b.node:
            discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexInfoText))
              .textColor(linkColor)
              .text("● " & agent.title & (if agent.role.len > 0: " (" & agent.role & ")" else: "") &
                (if agent.state == SubagentRequiresAction: " - needs input" else: ""))
          if (b.wasClicked() or b.wasFocusActivated()) and self.onOpenSessionRequested != nil:
            b.requestFocus()
            let target = agent.sessionId
            b.enqueueNextFrame(proc() = self.onOpenSessionRequested(self, target))
          discard b.focusHighlight()

  proc relayoutRows(self: ChatHistoryView, b: var UiBuilder) =
    ## Row heights are cached, so a disclosure toggled inside a row must remeasure the rows.
    b.enqueueNextFrame(proc() =
      let anchor = self.captureViewport()
      self.rebuildRows(anchor))

  const ChatGuideWidth = 16.0'f32

  proc renderChatGuide(self: ChatHistoryView, b: var UiBuilder, guide: ChatGuide) =
    ## Vertical line under the chevron of an expanded block. It fills the height of the
    ## enclosing layout, so stacked rows form one continuous line.
    b.pushId("guide-" & guide.id)
    defer: b.popId()
    b.node("chat-indent-guide"):
      discard b.size(ChatGuideWidth, 0).fillY()
      b.node("chat-indent-guide-hit"):
        discard b.position(5, 0).width(6).fillY()
        let hovered = b.wasHovered()
        if hovered:
          self.hoveredGuideNext = guide.id
        var color = b.themeTextStyle(UiStyleIndexMutedText).textColor
        color.a *= (if hovered or self.hoveredGuide == guide.id: 0.9'f32 else: 0.25'f32)
        b.node("chat-indent-guide-line"):
          discard b.position(2, 0).width(1).fillY().noHover().fillBackground()
            .backgroundColor(color)
        if b.wasClicked():
          let target = guide
          b.enqueueNextFrame(proc() =
            let anchor = self.captureViewport()
            if target.runId.len > 0:
              self.expandedRuns[target.runId] = false
            else:
              self.expanded[target.key] = false
            self.rebuildRows(anchor)
            self.markDirty())

  template withChatGuide(self: ChatHistoryView, b: var UiBuilder, enabled: bool,
      guide: ChatGuide, leading: float32, body: untyped) =
    ## Lays `body` out to the right of an indent guide placed `leading` px from the left.
    if enabled:
      b.layoutHorizontal:
        discard b.fillX().fitY().gap(0)
        if leading > 0:
          b.node:
            discard b.size(leading, 0)
        self.renderChatGuide(b, guide)
        b.layoutVertical:
          discard b.fillX().fitY()
          body
    else:
      body

  proc renderStepBody(self: ChatHistoryView, b: var UiBuilder, message: ChatMessage,
      content: ChatBlock) =
    let style = if content.kind == Output: UiStyleIndexMutedText else: UiStyleIndexDefaultText
    if content.sessionLink.len > 0:
      self.renderSessionLink(b, content)
    if content.files.len == 0:
      b.chatText(content.text, style, mono = true)
      return
    self.renderStepFiles(b, content)
    if content.text.len > 0:
      let key = (message.id, content.id & "#raw")
      var open = self.expanded.getOrDefault(key, false)
      let before = open
      b.chatDisclosure("Details", open)
      if open:
        let guide = ChatGuide(id: "details:" & message.id & "/" & content.id, key: key)
        self.withChatGuide(b, b.backendType != UiBackendType.Terminal, guide, 0):
          b.chatText(content.text, style, mono = true)
      if open != before:
        self.expanded[key] = open
        self.relayoutRows(b)
        self.markDirty()

  proc renderChatBlock(self: ChatHistoryView, b: var UiBuilder,
      message: ChatMessage, content: ChatBlock, step = false) =
    prof("chatHistory.renderBlock")
    var status = content.stepStatus
    let timing = self.stepTimings.getOrDefault((message.id, content.id))
    if status == StepPending and timing.finishedAt > 0:
      status = StepCompleted
    if step and status == StepUnknown:
      status = if timing.startedAt > 0 and timing.finishedAt == 0: StepPending
        else: StepCompleted
    let elapsed = if step: timing.elapsedLabel(epochTime()) else: ""
    if step and content.kind notin {Code, Output}:
      var details = content
      details.isThinking = false
      let key = (message.id, content.id)
      var expanded = self.expanded.getOrDefault(key, status == StepPending)
      let before = expanded
      b.chatDisclosure(if content.title.len > 0: content.title else: "Update",
        expanded, thinking = true, status = status, elapsed = elapsed, icon = content.stepKind)
      if expanded:
        let guide = ChatGuide(id: "step:" & message.id & "/" & content.id, key: key)
        self.withChatGuide(b, b.backendType != UiBackendType.Terminal, guide,
          if status != StepUnknown: 10.0'f32 else: 0.0'f32):
          self.renderChatBlock(b, message, details)
      if expanded != before:
        self.expanded[key] = expanded
        self.relayoutRows(b)
        self.markDirty()
      return
    case content.kind
    of Text:
      if message.role == Assistant:
        b.node:
          b.debugName("chat-agent-markdown")
          discard b.fillX().fitY()
          b.renderStreamingMarkdown(content.text, self.id2, message.id, content.id)
      else:
        b.chatText(content.text)
    of Heading:
      b.chatText(content.text, UiStyleIndexHeadingText, bold = true)
    of Code, Output:
      let label = if content.title.len > 0: content.title
        elif content.kind == Code: "Code" else: "Output"
      let key = (message.id, content.id)
      # A step is open while it runs and closes itself when done; an explicit toggle wins.
      let automatic = if step: status == StepPending else: not content.initiallyCollapsed
      var expanded = self.expanded.getOrDefault(key, automatic)
      let before = expanded
      let guided = expanded and (step or content.isThinking) and
        b.backendType != UiBackendType.Terminal
      b.layoutVertical:
        # With a guide there is no gap, so the line continues from the header into the body.
        discard b.fillX().fitY().backendGap(if guided: 0 else: 4, 0)
        b.chatDisclosure(label &
          (if content.subtitle.len > 0: "  /  " & content.subtitle else: "") &
          (if content.language.len > 0: "  /  " & content.language else: ""), expanded,
          thinking = step or content.isThinking, status = status, elapsed = elapsed,
          icon = content.stepKind)
        if expanded:
          if step or content.isThinking:
            b.layoutHorizontal:
              discard b.fillX().fitY().gap(0)
              if guided:
                if status != StepUnknown:
                  b.node:
                    discard b.size(10, 0)
                self.renderChatGuide(b, ChatGuide(
                  id: "step:" & message.id & "/" & content.id, key: key))
                b.node:
                  discard b.size(2, 0)
              else:
                b.node:
                  let indent = if b.backendType == UiBackendType.Terminal:
                      (if status == StepUnknown: 1 else: 2)
                    else:
                      (if status == StepUnknown: 18 else: 28)
                  discard b.size(indent.float32, 0)
              b.layoutVertical:
                discard b.fillX().fitY().gap(0)
                if guided:
                  b.node:
                    discard b.size(0, 4)
                b.layoutVertical:
                  b.debugName("chat-thinking-output")
                  var background = b.themeStyle(
                    if self.active: UiStyleIndexPanelActive else: UiStyleIndexPanel)[].fillColor
                  background.r *= 0.9'f32
                  background.g *= 0.9'f32
                  background.b *= 0.9'f32
                  discard b.fillX().fitY().fillBackground().backgroundColor(background)
                    .backendPadding(8, 0)
                  self.renderStepBody(b, message, content)
          else:
            b.chatText(content.text,
              if content.kind == Output: UiStyleIndexMutedText else: UiStyleIndexDefaultText,
              mono = true)
        if expanded != before:
          self.expanded[key] = expanded
          self.relayoutRows(b)
          self.markDirty()
    of Image:
      b.renderImage(content)
    of Interaction:
      self.renderInteraction(b, message.id, content)
    of Custom:
      if content.render != nil:
        b.node:
          content.render(b, content.text)
      else:
        b.chatText("Custom block has no renderer", UiStyleIndexErrorText)

  proc renderChatRow(b: var UiBuilder, index, userData: int)
      {.nimcall, gcsafe, raises: [].} =
    prof("chatHistory.renderRow")
    let self = cast[ChatHistoryView](userData)
    let row = self.rows[index]
    let message = self.messages[row.message]
    discard b.fitY()
    b.pushId(message.id)
    defer: b.popId()
    b.layoutVertical:
      discard b.fillX().fitY().backendPadding(8, 1).backendGap(6, 0)
      if b.backendType == UiBackendType.Terminal:
        discard b.paddingY(0)
        if row.run < 0 or row.content == -2:
          b.node:
            discard b.fillX().height(1)
      elif row.run >= 0:
        # Vertical padding goes inside the guided message so the indent line stays continuous.
        discard b.paddingY(0)
      if row.content == -2:
        let run = self.thinkingRuns[row.run]
        var expanded = self.expandedRuns.getOrDefault(run.id, not run.completed)
        let before = expanded
        b.chatDisclosure((if run.completed: "Completed " else: "Working: ") &
          $run.steps.len & (if run.steps.len == 1: " step" else: " steps"), expanded,
          thinking = true, elapsed = self.runTimings.getOrDefault(run.id).elapsedLabel(epochTime()))
        if expanded != before:
          let runId = run.id
          let open = expanded
          b.enqueueNextFrame(proc() =
            let anchor = self.captureViewport()
            self.expandedRuns[runId] = open
            self.rebuildRows(anchor))
        return
      if row.content == -1:
        b.layoutHorizontal:
          discard b.fillX().fitY().backendGap(4)
          if self.onForkRequested != nil and message.checkpointId.len > 0:
            if b.button("Fork"):
              let messageIndex = row.message
              let selectedMessage = message
              let callback = self.onForkRequested
              b.enqueueNextFrame(proc() =
                callback(self, messageIndex, selectedMessage))
          if self.onRestoreCheckpointRequested != nil and message.checkpointId.len > 0:
            if b.button("Restore checkpoint"):
              let messageIndex = row.message
              let selectedMessage = message
              let callback = self.onRestoreCheckpointRequested
              b.enqueueNextFrame(proc() =
                callback(self, messageIndex, selectedMessage))
      if row.content >= 0 and row.content < message.blocks.len:
        let content = message.blocks[row.content]
        b.pushId(content.id)
        if message.role == User:
          b.node("chat-user-row"):
            discard b.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow)
              .justifyContent(FlexJustifyEnd)
            let available = max(1.0'f32, b.currentNode.size.x * 0.9'f32)
            let textStyle = b.themeTextStyle(int(UiStyleIndexDefaultText))
            let naturalWidth =
              if content.kind == Text:
                b.measuredTextSize(content.text.toOpenArray(0, content.text.high),
                  textStyle.fontId, textStyle.fontSize)
              else:
                nuiMath.vec2(0, 0)
            b.layoutVertical("chat-user-message"):
              discard b.maxWidth(available).fitY().fillBackground()
                .styleIndex(b.themeStyleIndices.getOrDefault(
                  "chat-user-message", UiStyleIndexSelection.uint16))
                .backendPadding(8, 1).cornerRadius(4)
              # Wrapped text fills the bubble so it is laid out at the same width it was measured at.
              let wraps = content.kind == Text and
                naturalWidth.x + b.nodeStyle(b.currentNode).paddingX * 2 > available
              if wraps or content.kind == Image:
                # Images size themselves from the parent width, which must be known up front.
                discard b.width(available)
              else:
                discard b.fitX()
              if b.backendType == UiBackendType.Terminal:
                discard b.paddingY(0)
              if content.kind == Text:
                discard b.textStyleIndex(int(UiStyleIndexDefaultText)).text(content.text)
                if wraps:
                  discard b.wrapText().fillX().fitY()
                else:
                  discard b.fit()
              else:
                self.renderChatBlock(b, message, content)
        else:
          let guided = row.run >= 0 and b.backendType != UiBackendType.Terminal
          if guided:
            b.layoutHorizontal:
              discard b.fillX().fitY().gap(0)
              self.renderChatGuide(b, ChatGuide(
                id: "run:" & self.thinkingRuns[row.run].id,
                runId: self.thinkingRuns[row.run].id))
              b.layoutVertical("chat-agent-message"):
                discard b.fillX().fitY().paddingY(4)
                self.renderChatBlock(b, message, content, step = true)
          else:
            b.layoutVertical("chat-agent-message"):
              discard b.fillX().fitY()
              if row.run >= 0:
                discard b.backendPadding(8, 1).paddingY(0)
              self.renderChatBlock(b, message, content, step = row.run >= 0)
        b.popId()

  proc copyChat(self: ChatHistoryView): ChatHistoryView =
    prof("chatHistory.copyChat")
    result = ChatHistoryView.new()
    result.setMessages(self.messages)
    for key, expanded in self.expanded:
      result.expanded[key] = expanded
    for key, draft in self.interactionDrafts:
      result.interactionDrafts[key] = draft
    for key, draft in self.formDrafts:
      let copy = ChatFormDraft(errors: draft.errors)
      for fieldId, value in draft.fields:
        copy.fields[fieldId] = value
      result.formDrafts[key] = copy
    result.selectedOverlay = self.selectedOverlay
    result.selectedOverlayIndex = self.selectedOverlayIndex
    result.draft = self.draft
    result.promptHistory = self.promptHistory
    result.historyEntries = self.historyEntries
    result.historyIndex = self.historyIndex
    result.historyDraft = self.historyDraft
    result.sessions = self.sessions
    result.sessionErrors = self.sessionErrors
    result.sessionsLoading = self.sessionsLoading
    result.sessionsHaveMore = self.sessionsHaveMore
    result.sessionProviders = self.sessionProviders
    result.sessionTreeAutoExpanded = self.sessionTreeAutoExpanded
    result.newSessionLocation = self.newSessionLocation
    result.presentationStatus = self.presentationStatus
    result.statusMessage = self.statusMessage
    result.activity = self.activity
    result.managedByAgentChat = self.managedByAgentChat
    result.sessionIdentity = self.sessionIdentity
    result.cancelAvailable = self.cancelAvailable
    result.parentSessionId = self.parentSessionId
    result.parentTitle = self.parentTitle
    result.subagents = self.subagents
    result.onOpenSessionRequested = self.onOpenSessionRequested
    result.usage = self.usage
    result.commands = self.commands
    result.onSessionsRequested = self.onSessionsRequested
    result.onSessionProviderStartRequested = self.onSessionProviderStartRequested
    result.onProviderSessionsRequested = self.onProviderSessionsRequested
    result.onSessionListClosed = self.onSessionListClosed
    result.onSessionCreateRequested = self.onSessionCreateRequested
    result.onSessionCreateCancelled = self.onSessionCreateCancelled
    result.onPromptSubmitted = self.onPromptSubmitted
    result.attachmentPolicy = self.attachmentPolicy
    result.onSessionSelected = self.onSessionSelected
    result.onCancelRequested = self.onCancelRequested
    result.onModelSelected = self.onModelSelected
    result.onConfigSelected = self.onConfigSelected
    result.onModeSelected = self.onModeSelected
    result.onInteractionResponded = self.onInteractionResponded
    result.onRendered = self.onRendered
    result.onForkRequested = self.onForkRequested
    result.onRestoreCheckpointRequested = self.onRestoreCheckpointRequested
    result.thinkingRuns = self.thinkingRuns
    result.expandedRuns = self.expandedRuns
    result.stepTimings = self.stepTimings
    result.runTimings = self.runTimings
    result.collectRows()
    if self.list != nil:
      result.savedViewport = self.list.getViewportPosition()
      result.restoreViewport = true
      result.revealLatest = false

  proc chatHistorySetPromptHistory(self: ChatHistoryView, history: ChatPromptHistory) =
    if self.promptHistory == history:
      return
    if self.historyEntries.len > 0:
      self.draft = self.historyDraft
    self.promptHistory = history
    self.historyEntries.setLen(0)
    self.historyDraft.setLen(0)
    self.historyIndex = 0
    self.markDirty()

  proc chatHistorySetAttachmentPolicy(self: ChatHistoryView, policy: ChatAttachmentPolicy) =
    if self.attachmentPolicy == policy:
      return
    self.attachmentPolicy = policy
    self.markDirty()

  proc chatHistoryAttachmentCount(self: ChatHistoryView): int =
    self.attachments.len

  proc chatHistoryRemoveAttachment(self: ChatHistoryView, index: int) =
    if index in 0 ..< self.attachments.len:
      self.attachments.delete index
      self.markDirty()

  proc attachmentBytes(self: ChatHistoryView): int =
    for item in self.attachments:
      if item.kind == PromptImage:
        result += item.sizeBytes

  proc chatHistoryAddAttachment(self: ChatHistoryView, path: string): string =
    if not self.attachmentPolicy.allowImages and not self.attachmentPolicy.allowFiles:
      return "This agent does not accept attachments."
    var absolute = path
    var size = 0
    try:
      absolute = absolutePath(path)
      if not fileExists(absolute):
        return "Only regular files can be attached: " & path
      size = int(getFileSize(absolute))
    except CatchableError as error:
      return "Cannot attach " & path & ": " & error.msg
    for item in self.attachments:
      if item.path == absolute:
        return "Already attached: " & item.name
    if self.attachments.len >= MaxPromptAttachments:
      return "At most " & $MaxPromptAttachments & " attachments are allowed."
    let name = extractFilename(absolute)
    var data: string
    try:
      data = readFile(absolute)
    except CatchableError as error:
      return "Cannot read " & name & ": " & error.msg
    let probe = probeImage(data)
    if probe.mime.len > 0:
      if size > MaxPromptFileBytes:
        return name & " is larger than " & $(MaxPromptFileBytes div (1024 * 1024)) & " MB."
      if self.attachmentBytes() + size > MaxPromptAttachmentBytes:
        return "Attachments exceed " & $(MaxPromptAttachmentBytes div (1024 * 1024)) & " MB in total."
      if not self.attachmentPolicy.allowImages:
        return "This agent does not accept images."
      if size > MaxChatImageEncodedBytes:
        return name & " is larger than " & $(MaxChatImageEncodedBytes div (1024 * 1024)) & " MB."
      if probe.width <= 0 or probe.height <= 0 or probe.width > MaxChatImageDimension or
          probe.height > MaxChatImageDimension or probe.width * probe.height > MaxChatImagePixels:
        return name & ": image dimensions " & $probe.width & "x" & $probe.height &
          " are not supported."
      self.attachments.add ChatPromptBlock(kind: PromptImage, name: name, path: absolute,
        mimeType: probe.mime, data: move(data), sizeBytes: size,
        width: probe.width, height: probe.height)
    else:
      if not self.attachmentPolicy.allowFiles:
        return "This agent does not accept files."
      self.attachments.add ChatPromptBlock(kind: PromptFile, name: name, path: absolute,
        sizeBytes: size)
    self.markDirty()
    ""

  proc addImageData(self: ChatHistoryView, name: string, data: string): string =
    ## Attaches an in-memory image (for example from the clipboard).
    if not self.attachmentPolicy.allowImages:
      return "This agent does not accept images."
    if self.attachments.len >= MaxPromptAttachments:
      return "At most " & $MaxPromptAttachments & " attachments are allowed."
    if data.len > MaxChatImageEncodedBytes:
      return "The image is larger than " & $(MaxChatImageEncodedBytes div (1024 * 1024)) & " MB."
    if self.attachmentBytes() + data.len > MaxPromptAttachmentBytes:
      return "Attachments exceed " & $(MaxPromptAttachmentBytes div (1024 * 1024)) & " MB in total."
    let probe = probeImage(data)
    if probe.mime.len == 0:
      return "Unsupported image format (PNG, JPEG, GIF and BMP are supported)."
    if probe.width <= 0 or probe.height <= 0 or probe.width > MaxChatImageDimension or
        probe.height > MaxChatImageDimension or probe.width * probe.height > MaxChatImagePixels:
      return "Image dimensions " & $probe.width & "x" & $probe.height & " are not supported."
    let extension = case probe.mime
      of "image/jpeg": "jpg"
      else: probe.mime[6 .. ^1]
    self.attachments.add ChatPromptBlock(kind: PromptImage,
      name: "pasted-image-" & $(self.nextContentId + 1) & "." & extension,
      mimeType: probe.mime, data: data, sizeBytes: data.len,
      width: probe.width, height: probe.height)
    inc self.nextContentId
    self.markDirty()
    ""

  proc chatHistoryRestorePrompt(self: ChatHistoryView, prompt: ChatPrompt) =
    var text: string
    for item in prompt.blocks:
      case item.kind
      of PromptText:
        if text.len > 0:
          text.add '\n'
        text.add item.text
      else:
        var duplicate = false
        for existing in self.attachments:
          if existing.path.len > 0 and existing.path == item.path:
            duplicate = true
            break
        if not duplicate:
          self.attachments.add item
    if self.draft.len == 0 and text.len > 0:
      self.draft = text
      if self.promptStorage != nil:
        self.promptStorage.cursorPos = self.draft.len
        self.promptStorage.selectionActive = false
    self.markDirty()

  proc navigatePromptHistory(self: ChatHistoryView, older: bool) =
    if self.promptHistory == nil:
      return
    if self.historyEntries.len == 0:
      if not older or self.promptHistory.prompts.len == 0:
        return
      self.historyEntries = self.promptHistory.prompts
      self.historyIndex = self.historyEntries.len
      self.historyDraft = self.draft
    if older:
      self.historyIndex = max(0, self.historyIndex - 1)
    else:
      self.historyIndex = min(self.historyEntries.len, self.historyIndex + 1)
    if self.historyIndex == self.historyEntries.len:
      self.draft = self.historyDraft
      self.historyEntries.setLen(0)
      self.historyDraft.setLen(0)
    else:
      self.draft = self.historyEntries[self.historyIndex]
    if self.promptStorage != nil:
      self.promptStorage.cursorPos = self.draft.len
      self.promptStorage.selectionActive = false
    self.markDirty()

  proc matchingCommands(self: ChatHistoryView): seq[ChatCommand] =
    if self.commandDismissed or self.draft.len == 0 or self.draft[0] != '/' or
        self.draft.find({' ', '\t', '\r', '\n'}) >= 0:
      return
    let prefix = self.draft[1 .. ^1].toLowerAscii()
    for command in self.commands:
      if command.name.len > 0 and command.name.toLowerAscii().contains(prefix):
        result.add command

  proc insertCommand(self: ChatHistoryView, command: ChatCommand) =
    self.draft = "/" & command.name & " "
    self.commandDismissed = true
    self.commandDraft = self.draft
    if self.promptStorage != nil:
      self.promptStorage.cursorPos = self.draft.len
      self.promptStorage.selectionActive = false
    self.markDirty()

  proc submitPrompt(self: ChatHistoryView, b: var UiBuilder) =
    let value = self.draft.strip
    if value.len == 0 and self.attachments.len == 0:
      return
    if self.onPromptSubmitted != nil:
      let callback = self.onPromptSubmitted
      var prompt = textPrompt(value)
      prompt.blocks.add self.attachments
      if self.promptHistory != nil and value.len > 0:
        self.promptHistory.prompts.add value
      self.historyEntries.setLen(0)
      self.historyDraft.setLen(0)
      self.draft.setLen(0)
      self.attachments.setLen(0)
      self.markDirty()
      b.enqueueNextFrame(proc() = callback(self, prompt))
    else:
      log lvlError, "Cannot submit chat prompt without a provider callback"

  proc requestCancel(self: ChatHistoryView) =
    if self.onCancelRequested == nil:
      log lvlError, "Cannot cancel chat: no provider callback is attached"
      return
    self.onCancelRequested(self)

  proc presentationLabel(self: ChatHistoryView): string =
    if self.statusMessage.len > 0:
      return self.statusMessage
    case self.presentationStatus
    of ChatReady: "Ready"
    of ChatLoading: "Loading chat..."
    of ChatDisconnected: "Disconnected"
    of ChatFailed: "Chat provider failed"

  proc sessionDescription(self: ChatHistoryView): string =
    let title = self.sessionIdentity.sessionName.strip()
    if title.len > 0 and title != self.sessionIdentity.sessionId:
      return title.splitWhitespace().join(" ")
    for message in self.messages:
      if message.role != User:
        continue
      for content in message.blocks:
        if content.kind != Text:
          continue
        let words = content.text.splitWhitespace()
        if words.len == 0:
          continue
        for index, word in words:
          if result.len > 0:
            result.add " "
          result.add word
          if word[^1] in {'.', '!', '?'}:
            return
          if index == 19:
            if words.len > 20:
              result.add "..."
            return
        return
    if self.managedByAgentChat: "New session" else: "Chat"

  proc buildChatStatus(self: ChatHistoryView, b: var UiBuilder) =
    b.layoutHorizontal:
      b.debugName("chat-header-status")
      discard b.fillX().fitY().flex(1, 1, 0).minWidth(0).backendGap(8, 1)
        .flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
      b.node:
        b.debugName("chat-header-provider")
        let style = b.themeTextStyle(UiStyleIndexDefaultText)
        var color = style.textColor
        color.a *= 0.65'f32
        discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexDefaultText))
          .fontSize(if b.backendType == UiBackendType.Terminal: style.fontSize else: style.fontSize * 0.85'f32)
          .textColor(color).text(self.sessionIdentity.providerName)
      if self.parentSessionId.len > 0 and not self.showSessions:
        # Subagent transcript: the parent's title (a link back) above the subagent's own title.
        b.layoutVertical:
          b.debugName("chat-header-session")
          discard b.fitY().flex(1, 1, 0).minWidth(0).maskChildren()
          let parentLabel = if self.parentTitle.strip().len > 0:
            self.parentTitle.splitWhitespace().join(" ")
          else: "Parent session"
          b.layoutHorizontal:
            b.debugName("chat-header-parent")
            discard b.fillX().fitY().noChildHover()
              .flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
              .focusable({FocusTabStop, FocusActivatable}).semanticRole(SemanticButton)
              .semanticLabel("Back to " & parentLabel)
            var linkColor = b.themeTextStyle(UiStyleIndexInfoText).textColor
            if not b.wasHovered(includeChildren = true):
              linkColor.a *= 0.85'f32
            b.node:
              discard b.fitY().flex(1, 1, 0).minWidth(0).maskChildren()
                .textStyleIndex(int(UiStyleIndexInfoText)).textColor(linkColor).text(parentLabel)
            if (b.wasClicked() or b.wasFocusActivated()) and
                self.onOpenSessionRequested != nil:
              b.requestFocus()
              let parentId = self.parentSessionId
              b.enqueueNextFrame(proc() = self.onOpenSessionRequested(self, parentId))
            discard b.focusHighlight()
          b.node:
            b.debugName("chat-header-subagent")
            discard b.fitY().fillX().minWidth(0).maskChildren()
              .textStyleIndex(int(UiStyleIndexDefaultText)).textFlags({UiTextFlag.Bold})
              .text(self.sessionDescription())
      else:
        b.node:
          b.debugName("chat-header-session")
          discard b.fitY().flex(1, 1, 0).minWidth(0).maskChildren()
            .textStyleIndex(int(UiStyleIndexDefaultText)).textFlags({UiTextFlag.Bold})
            .text(if self.showSessions: "Sessions"
              else: self.sessionDescription())
      b.node:
        b.debugName("chat-header-activity")
        let status = if self.notice.len > 0: self.notice
          elif self.presentationStatus != ChatReady: self.presentationLabel()
          elif self.managedByAgentChat:
            case self.activity
            of ChatActivityUnknown: "Unknown"
            of ChatActivityIdle: "Idle"
            of ChatActivityActive: "Active"
          else: self.presentationLabel()
        discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText)).text(status)

  proc formatTokens(n: int64): string =
    if n >= 1_000_000: formatFloat(n.float / 1_000_000, ffDecimal, 1) & "M"
    elif n >= 1000: formatFloat(n.float / 1000, ffDecimal, 1) & "k"
    else: $n

  proc contextLabel(usage: ChatUsage): string =
    if usage.contextSize <= 0:
      return ""
    let percent = int(usage.contextUsed.float * 100 / usage.contextSize.float)
    "Context: " & formatTokens(usage.contextUsed) & " / " &
      formatTokens(usage.contextSize) & " (" & $percent & "%)"

  proc creditLabel(usage: ChatUsage): string =
    if not usage.hasCost:
      return ""
    "Credits: " & formatFloat(usage.cost, ffDecimal, 2) &
      (if usage.currency.len > 0 and usage.currency != "credits": " " & usage.currency else: "")

  proc chatComposerButton(b: var UiBuilder, label, source, fallback: string): bool =
    let index = b.nodes.len
    result = b.button("")
    b.withParent(index):
      b.currentNode.flags.excl DrawText
      b.debugName("chat-" & label.toLowerAscii())
      discard b.semanticLabel(label).noChildHover().flex(0, 0)
      if b.backendType == UiBackendType.Terminal:
        discard b.padding(0)
      b.node:
        discard b.textStyleIndex(int(UiStyleIndexButtonText))
        if b.backendType == UiBackendType.Terminal or
            not b.svg(source, 16, 16, b.themeTextStyle(UiStyleIndexButtonText).textColor, pixelSnap = true):
          discard b.fit().text(fallback)

  proc buildInteractionOverlay(b: var UiBuilder, nodeIndex, userData: int) =
    let self = cast[ChatHistoryView](userData)
    let parent = b.frame.nodes[nodeIndex].parent
    if parent >= 0:
      b.frame.nodes[nodeIndex].pos.y = max(0.0'f32,
        b.frame.nodes[parent].size.y - b.frame.nodes[nodeIndex].size.y)
    let interactions = self.overlayInteractions()
    let selected = self.selectedOverlayPosition(interactions)
    if selected < 0:
      return
    let selectedKey = interactions[selected]
    let messages = if self.showSessions: self.connectionInteractions
      else: self.messages & self.connectionInteractions
    for message in messages:
      for content in message.blocks:
        if (message.id, content.id) == selectedKey and
            content.kind == Interaction and content.overlay:
          b.pushId(message.id)
          b.pushId(content.id)
          self.renderInteraction(b, message.id, content, pinned = true,
            overlayIndex = selected, overlayCount = interactions.len)
          b.popId()
          b.popId()
          return

  proc buildCommandRow(b: var UiBuilder, itemIndex, userData: int) =
    let self = cast[ChatHistoryView](userData)
    if itemIndex < 0 or itemIndex >= self.commandMatches.len:
      return
    let command = self.commandMatches[itemIndex]
    let label = "/" & command.name &
      (if command.inputHint.len > 0: "  " & command.inputHint else: "")
    discard b.fitY()
    b.node("chat-command-row"):
      discard b.fillX().fitY().styleIndex(UiStyleIndexMenuItem)
        .backendPadding(2, 0).flexLayout().flexDirection(FlexDirectionRow)
        .alignItems(FlexAlignCenter).backendGap(8).noChildHover()
        .focusable({FocusTabStop, FocusActivatable})
        .semanticRole(SemanticButton).semanticLabel(label & " " & command.description)
      if itemIndex == self.commandSelection:
        discard b.fillBackground().backgroundColor(
          b.themeStyle(UiStyleIndexMenuItemSelected)[].fillColor)
      elif b.wasHovered() or b.isFocused():
        discard b.fillBackground().backgroundColor(
          b.themeStyle(UiStyleIndexMenuItemHover)[].fillColor)
      b.node:
        discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexDefaultText)).text(label)
      if command.description.len > 0:
        b.node("chat-command-details"):
          discard b.fitY().flex(1, 1, 0).maskChildren().flexLayout()
            .flexDirection(FlexDirectionRow).justifyContent(FlexJustifyEnd)
          b.node:
            discard b.fit().flex(0, 1, 0).maskChildren()
              .textStyleIndex(int(UiStyleIndexMutedText)).text(command.description)
      if b.wasClicked() or b.wasFocusActivated():
        discard b.requestFocus(self.promptNodeId)
        let epoch = self.commandEpoch
        let draft = self.draft
        b.enqueueNextFrame(proc() =
          if self.commandEpoch == epoch and self.draft == draft and
              self.overlayInteractions().len == 0:
            self.insertCommand(command))

  proc buildCommandOverlay(b: var UiBuilder, nodeIndex, userData: int) =
    let self = cast[ChatHistoryView](userData)
    let parent = b.frame.nodes[nodeIndex].parent
    if parent >= 0:
      b.frame.nodes[nodeIndex].pos.y = max(0.0'f32,
        b.frame.nodes[parent].size.y - b.frame.nodes[nodeIndex].size.y)
    self.commandMatches = self.matchingCommands()
    if self.commandMatches.len == 0:
      return
    let style = b.themeTextStyle(int(UiStyleIndexDefaultText))
    let textHeight = if b.backendType == UiBackendType.Terminal: 1.0'f32
      else: max(1.0'f32, b.getTextArrangement("M", style.fontId, style.fontSize).size.y)
    let rowHeight = textHeight + (if b.backendType == UiBackendType.Terminal: 0.0'f32 else: 4.0'f32)
    b.node("chat-command-list"):
      discard b.anchors(0, 1, 1, 1).pivot(0, 1).finishAnchors().fitY()
        .maxHeight(b.frame.nodes[nodeIndex].size.y)
        .fillBackground().styleIndex(UiStyleIndexHeader).backendPadding(8, 0)
        .maskChildren()
      if self.commandFollowSelection and self.commandList != nil:
        if self.commandList.ensureItemVisible(self.commandSelection,
            self.commandList.viewportHeight, 0):
          self.commandFollowSelection = false
      self.commandList = b.dynamicVirtualList(self.commandMatches.len, rowHeight,
        buildCommandRow, cast[int](self))

  proc buildLatestOverlay(b: var UiBuilder, nodeIndex, userData: int) =
    let self = cast[ChatHistoryView](userData)
    if self.revealLatest or self.atLatest():
      return
    const arrowSvg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\">" &
      "<path fill=\"none\" stroke=\"white\" stroke-width=\"2\" " &
      "stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"M12 4 V20 M5 13 L12 20 L19 13\"/></svg>"
    let buttonIndex = b.nodes.len
    if b.chatComposerButton("Latest", arrowSvg, "↓"):
      b.enqueueNextFrame(proc() =
        self.revealLatest = true
        self.markDirty())
    b.withParent(buttonIndex):
      let right = if b.backendType == UiBackendType.Terminal: 2.0'f32 else: 18.0'f32
      let bottom = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 8.0'f32
      discard b.anchors(1, 1, 1, 1).offsets(-right, -bottom, -right, -bottom)
        .pivot(1, 1).finishAnchors()

  proc pinnedUserRow(self: ChatHistoryView): int =
    let visible = self.list.visibleItemRange()
    if visible.last < visible.first:
      return -1
    var low = 0
    var high = self.userRows.len
    while low < high:
      let middle = (low + high) div 2
      if self.userRows[middle] <= visible.first:
        low = middle + 1
      else:
        high = middle
    if low == 0:
      return -1
    var position = low - 1
    let message = self.rows[self.userRows[position]].message
    while position > 0 and self.rows[self.userRows[position - 1]].message == message:
      dec position
    let first = self.userRows[position]
    while position < self.userRows.len and
        self.rows[self.userRows[position]].message == message:
      if self.userRows[position] >= visible.first and self.userRows[position] <= visible.last:
        return -1
      inc position
    first

  proc pinnedPromptText(b: var UiBuilder, message: ChatMessage, width: float32): string =
    var value = ""
    for content in message.blocks:
      if content.kind == Interaction and content.overlay:
        continue
      let part = if content.kind == Image:
          (if content.text.len > 0: "[Image: " & content.text & "]" else: "[Image]")
        else:
          content.text
      if part.len > 0:
        if value.len > 0:
          value.add '\n'
        value.add part
      if value.len >= 4096:
        break
    if value.len == 0:
      value = "[Attachment]"
    let style = b.themeTextStyle(UiStyleIndexDefaultText)
    let lineHeight = max(1.0'f32, b.getTextArrangement("M", style.fontId, style.fontSize).size.y)
    let maxHeight = lineHeight * 2
    let textWidth = max(1.0'f32, width)
    if value.len <= 4096 and
        b.getTextArrangement(value, style.fontId, style.fontSize, textWidth).size.y <= maxHeight:
      return value
    var boundaries = @[0]
    for index in 1 ..< min(value.len, 4096):
      if (value[index].ord and 0xC0) != 0x80:
        boundaries.add index
    var low = 0
    var high = boundaries.len
    while low < high:
      let middle = (low + high) div 2
      let candidate = value[0 ..< boundaries[middle]] & "..."
      if b.getTextArrangement(candidate, style.fontId, style.fontSize, textWidth).size.y <= maxHeight:
        low = middle + 1
      else:
        high = middle
    value[0 ..< boundaries[max(0, low - 1)]] & "..."

  proc buildPinnedPromptShadow(b: var UiBuilder, nodeIndex, panelIndex: int) =
    let panel = b.frame.nodes[panelIndex]
    b.frame.nodes[nodeIndex].pos.y = panel.pos.y + panel.size.y
    var commands = b.frame.arena[].allocEmptyArray(5, UiRenderCommand)
    for y in 0 ..< 5:
      let opacity = (5 - y).float32 / 5
      commands.add UiRenderCommand(kind: CmdRectFill,
        pos: nuiMath.vec2(0, y.float32), size: nuiMath.vec2(panel.size.x, 1),
        color: rgba(0.0'f32, 0.0'f32, 0.0'f32, 0.24'f32 * opacity * opacity))
    b.withParent(nodeIndex):
      discard b.customRenderCommands(commands)

  proc buildPinnedPrompt(b: var UiBuilder, nodeIndex, userData: int) =
    let self = cast[ChatHistoryView](userData)
    let rowIndex = self.pinnedUserRow()
    if rowIndex < 0:
      return
    let message = self.messages[self.rows[rowIndex].message]
    let scrollbar = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 10.0'f32
    let padding = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 8.0'f32
    let width = max(1.0'f32,
      (b.frame.nodes[nodeIndex].size.x - scrollbar - padding * 2) * 0.9'f32)
    let text = b.pinnedPromptText(message, width - padding * 2)
    let panelIndex = b.nodes.len
    b.node("chat-pinned-prompt-bar"):
      discard b.anchorsX(0, 1).offsetsX(0, -scrollbar).finishAnchors().fitY()
        .fillBackground().styleIndex(if self.active: UiStyleIndexPanelActive else: UiStyleIndexPanel)
        .backendPadding(8, 0).maskChildren()
      b.node:
        discard b.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow)
          .justifyContent(FlexJustifyEnd)
        b.node("chat-pinned-prompt"):
          discard b.width(width).fitY().fillBackground()
            .styleIndex(b.themeStyleIndices.getOrDefault(
              "chat-user-message", UiStyleIndexSelection.uint16))
            .backendPadding(8, 1).cornerRadius(4).noChildHover()
            .focusable({FocusTabStop, FocusActivatable}).semanticRole(SemanticButton)
            .textStyleIndex(int(UiStyleIndexDefaultText)).wrapText().text(text)
          if b.backendType == UiBackendType.Terminal:
            discard b.paddingY(0)
          if b.wasClicked() or b.wasFocusActivated():
            let messageId = message.id
            b.enqueueNextFrame(proc() =
              for index in self.userRows:
                if self.messages[self.rows[index].message].id == messageId:
                  self.revealLatest = false
                  discard self.list.scrollToItemAtOffset(index, 0)
                  self.markDirty()
                  break)
    if b.backendType != UiBackendType.Terminal:
      b.node("chat-pinned-prompt-shadow"):
        discard b.anchorsX(0, 1).offsetsX(0, -scrollbar).finishAnchors()
          .height(5).noHover().noChildHover()
          .deferBuild(buildPinnedPromptShadow, panelIndex)

  proc chatInputPanel(self: ChatHistoryView, b: var UiBuilder) =
    let styleIndex = if self.promptNodeId != noneNodeId() and
        b.focusedNode == self.promptNodeId:
      UiStyleIndexTextFieldFocused
    else:
      UiStyleIndexTextField
    let background = b.themeStyle(styleIndex)[].fillColor
    discard b.fillX().fitY().flex(0, 0).backendGap(8).cornerRadius(4)
      .fillBackground().backgroundColor(background).backendPadding(12, 1)

  proc queueConfigMenuToggle(self: ChatHistoryView, b: var UiBuilder, menuId: string) =
    b.enqueueNextFrame(proc() =
      self.configMenuOpen = if self.configMenuOpen == menuId: "" else: menuId
      self.markDirty())

  proc queueConfigSelection(self: ChatHistoryView, b: var UiBuilder,
      callback: ChatConfigSelected, configId, value: string) =
    b.enqueueNextFrame(proc() =
      self.configMenuOpen = ""
      self.markDirty()
      callback(self, configId, value))

  proc queueModelOrModeSelection(self: ChatHistoryView, b: var UiBuilder,
      callback: ChatModelSelected, value: string) =
    b.enqueueNextFrame(proc() =
      self.configMenuOpen = ""
      self.markDirty()
      callback(self, value))

  proc positionConfigMenu(b: var UiBuilder, nodeIndex, buttonIndex: int) =
    let button = b.frame.nodes[buttonIndex]
    let anchor = b.absoluteNodePos(buttonIndex)
    let size = b.frame.nodes[nodeIndex].size
    let extent = b.frameCtx.viewportSize
    var y = anchor.y + button.size.y
    if y + size.y > extent.y:
      y = anchor.y - size.y
    b.frame.nodes[nodeIndex].pos.x = clamp(anchor.x, 0.0'f32, max(0.0'f32, extent.x - size.x))
    b.frame.nodes[nodeIndex].pos.y = clamp(y, 0.0'f32, max(0.0'f32, extent.y - size.y))

  proc configChoiceLabel(choice: ChatConfigChoice, currentValue: string): string =
    (if choice.value == currentValue: "● " else: "  ") &
      (if choice.group.len > 0: choice.group & " / " else: "") &
      (if choice.name.len > 0: choice.name else: choice.value)

  proc renderConfigSelector(self: ChatHistoryView, b: var UiBuilder,
      menuId, label, currentValue: string, choices: seq[ChatConfigChoice],
      configId = "") =
    b.pushId(menuId)
    let buttonIndex = b.nodes.len
    if b.button(label & " ▾"):
      self.queueConfigMenuToggle(b, menuId)
    b.withParent(buttonIndex):
      discard b.flex(0, 1).minWidth(0).maskChildren()
    if self.configMenuOpen == menuId:
      let textStyle = b.themeTextStyle(int(UiStyleIndexButtonText))[]
      let buttonStyle = b.themeStyle(UiStyleIndexButton)[]
      let menuStyle = b.themeStyle(UiStyleIndexMenu)[]
      let gap = if b.backendType == UiBackendType.Terminal: 0.0'f32 else: 2.0'f32
      let scrollbarWidth = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 10.0'f32
      var textWidth = 0.0'f32
      var textHeight = 1.0'f32
      for choice in choices:
        let size = b.getTextArrangement(choice.configChoiceLabel(currentValue),
          textStyle.fontId, textStyle.fontSize).size
        textWidth = max(textWidth, size.x)
        textHeight = max(textHeight, size.y)
      let extent = b.frameCtx.viewportSize
      let rowHeight = textHeight + buttonStyle.paddingY * 2
      let width = min(extent.x, textWidth +
        (buttonStyle.paddingX + menuStyle.paddingX + scrollbarWidth) * 2)
      let height = min(extent.y * 0.6'f32,
        choices.len.float32 * (rowHeight + gap) - gap + menuStyle.paddingY * 2)
      let anchor = b.absoluteNodePosPrev(b.nodes[buttonIndex].id, buttonIndex)
      var popupIndex = -1
      b.withParent(b.overlays):
        b.node("chat-config-overlay"):
          popupIndex = b.currentNodeIndex
          discard b.position(anchor.x, anchor.y).size(width, height)
            .layout(LayoutVertical).styleIndex(UiStyleIndexMenu).fillBackground()
            .semanticRole(SemanticMenu).maskChildren().deferPostProcess()
            .deferBuild(positionConfigMenu, buttonIndex)
          b.scrollBox:
            discard b.fillX().fitY()
            b.layoutVertical("chat-config-values"):
              discard b.fillX().fitY().backendGap(2, 0).paddingX(scrollbarWidth)
              for index, choice in choices:
                b.pushId(index.uint64)
                let choiceIndex = b.nodes.len
                if b.button(choice.configChoiceLabel(currentValue)):
                  if configId.len > 0:
                    self.queueConfigSelection(b, self.onConfigSelected, configId, choice.value)
                  else:
                    self.queueModelOrModeSelection(b,
                      if menuId == "model": self.onModelSelected else: self.onModeSelected,
                      choice.value)
                b.withParent(choiceIndex):
                  discard b.fitX(false).fillX().maskChildren()
                b.popId()
      let input = b.frameCtx.input
      if KeyEscape in input.keysPressed or
          (MouseLeft in input.mousePressed and
            not b.wasHovered(popupIndex, includeChildren = true) and
            not b.wasHovered(buttonIndex, includeChildren = true)):
        self.configMenuOpen = ""
        self.markDirty()
    b.popId()

  proc clipboardFilePaths(b: var UiBuilder): seq[string] =
    ## Files on the clipboard: a native file list on Windows, otherwise (or additionally)
    ## text consisting only of paths of existing regular files, one per line.
    when defined(windows):
      type Utf16 = uint16
      proc openClipboard(owner: pointer): int32 {.importc: "OpenClipboard", stdcall, dynlib: "user32".}
      proc closeClipboard(): int32 {.importc: "CloseClipboard", stdcall, dynlib: "user32".}
      proc getClipboardData(format: uint32): pointer {.importc: "GetClipboardData", stdcall, dynlib: "user32".}
      proc dragQueryFileW(drop: pointer, index: uint32, buffer: ptr Utf16, size: uint32): uint32 {.
        importc: "DragQueryFileW", stdcall, dynlib: "shell32".}
      if openClipboard(nil) != 0:
        defer: discard closeClipboard()
        let drop = getClipboardData(15) # CF_HDROP
        if drop != nil:
          let count = dragQueryFileW(drop, 0xFFFFFFFF'u32, nil, 0)
          for i in 0'u32 ..< min(count, 64'u32):
            let length = int(dragQueryFileW(drop, i, nil, 0))
            if length <= 0:
              continue
            var buffer = newSeq[Utf16](length + 1)
            if dragQueryFileW(drop, i, addr buffer[0], uint32(length + 1)) > 0:
              result.add $cast[WideCString](addr buffer[0])
          if result.len > 0:
            return
    if b.readClipboardFn == nil:
      return
    for line in b.readClipboardFn().splitLines:
      let path = line.strip(chars = {' ', '\t', '\r', '"'})
      if path.len == 0:
        continue
      try:
        if not isAbsolute(path) or not fileExists(path):
          return @[]
      except CatchableError:
        return @[]
      result.add path

  proc pasteClipboardFiles(self: ChatHistoryView, b: var UiBuilder): bool =
    ## Attaches files from the clipboard; false if it holds no files (normal text paste).
    if not (self.attachmentPolicy.allowImages or self.attachmentPolicy.allowFiles):
      return false
    let files = clipboardFilePaths(b)
    if files.len == 0:
      if b.readClipboardFn != nil and b.readClipboardFn().len > 0:
        return false # text wins over an accompanying image
      let platform = getService(PlatformService)
      if platform.isNone or platform.get.platform == nil:
        return false
      let image = platform.get.platform.getClipboardImage()
      if image.data.len == 0:
        return false
      let error = self.addImageData("", image.data)
      if error.len > 0:
        self.notice = error
      return true
    var errors: seq[string]
    for path in files:
      let error = self.chatHistoryAddAttachment(path)
      if error.len > 0:
        errors.add error
    if errors.len > 0:
      self.notice = errors.join(" ")
    self.markDirty()
    true

  proc handleExternalDrop(self: ChatHistoryView, b: var UiBuilder) =
    ## Makes the whole chat a target for files dragged in from the OS. A drop over
    ## the chat is always claimed so it is not opened as an editor file.
    if not b.beginDrop(includeChildren = true):
      return
    let external = b.externalDragData()
    if external == nil:
      return
    let allowed = self.onPromptSubmitted != nil and
      (self.attachmentPolicy.allowImages or self.attachmentPolicy.allowFiles)
    if allowed:
      discard b.borderWidth(2).borderColor(b.themeStyle(UiStyleIndexAccent)[].fillColor)
    if b.endDrop(allowed):
      var errors: seq[string]
      for path in external.files:
        let error = self.chatHistoryAddAttachment(path)
        if error.len > 0:
          errors.add error
      if errors.len > 0:
        self.notice = errors.join(" ")
      self.markDirty()
    elif b.dragReleased():
      self.notice = "This agent does not accept attachments."
      self.markDirty()

  proc buildChatContent(self: ChatHistoryView, b: var UiBuilder) =
    prof("chatHistory.buildContent")
    if self.hoveredGuide != self.hoveredGuideNext:
      self.hoveredGuide = self.hoveredGuideNext
      self.markDirty()
    self.hoveredGuideNext = ""
    self.notifyNewInteractions()
    if self.overlayInteractions().len > 0:
      self.configMenuOpen = ""
    let followLatest = self.revealLatest or self.atLatest()
    self.interactionInputNodes.setLen(0)
    self.interactionInputSessionList = false
    if self.commandDraft != self.draft:
      self.commandDraft = self.draft
      self.commandSelection = 0
      self.commandDismissed = false
      self.commandFollowSelection = true
    b.node("chat-history-body"):
      discard b.fill().flexLayout().flexDirection(FlexDirectionColumn).backendGap(4)
      self.handleExternalDrop(b)
      var interactionOverlay = -1
      var commandOverlay = -1
      b.node("chat-history-list"):
        discard b.fillX().flex(1, 1, 0).maskChildren()
        let previous = self.list
        let listStart = b.nodes.len
        self.list = b.anchoredVirtualList(self.rows.len,
          if b.backendType == UiBackendType.Terminal: 4.0'f32 else: 100.0'f32,
          renderChatRow, cast[int](self))
        var userScrolling = false
        let input = b.frameCtx.input
        for index in listStart ..< b.nodes.len:
          if b.nodes[index].id == b.previousOutput.scrolledId and
              Scrollable in b.nodes[index].flags:
            userScrolling = abs(input.wheel.y) > 0.0001'f32 or
              abs(b.middleDragScroll.y) > 0.0001'f32
        if MouseLeft in input.mouseDown:
          for index in [self.list.scrollbarTrackIndex, self.list.scrollbarThumbIndex]:
            if index >= 0 and b.wasHeld(index, includeChildren = true):
              userScrolling = true
        if userScrolling:
          self.revealLatest = false
        elif followLatest and not self.restoreViewport:
          self.revealLatest = true
        if previous != nil and previous != self.list:
          let position = previous.getViewportPosition()
          self.list.setViewportPosition(position.itemIndex, position.pixelOffset)
        if self.restoreViewport:
          self.list.setViewportPosition(self.savedViewport.itemIndex, self.savedViewport.pixelOffset)
          self.restoreViewport = false
        if self.revealLatest and self.rows.len > 0:
          # Seek directly to the last block, rather than measuring the intervening history.
          self.list.scrollToEnd()
          self.revealLatest = false
        b.node:
          b.debugName("chat-latest-overlay")
          discard b.anchors(0, 0, 1, 1).finishAnchors().noHover()
          discard b.deferBuild(buildLatestOverlay, cast[int](self))
        b.node:
          b.debugName("chat-pinned-prompt-overlay")
          discard b.anchors(0, 0, 1, 1).finishAnchors().noHover()
          discard b.deferBuild(buildPinnedPrompt, cast[int](self))
        if self.overlayInteractions().len > 0:
          b.node("chat-interaction-overlay"):
            interactionOverlay = b.currentNodeIndex
            discard b.anchors(0, 0, 1, 1)
              .maxHeight(if b.backendType == UiBackendType.Terminal: 8 else: 200)
              .finishAnchors()
              .fillBackground().styleIndex(UiStyleIndexHeader).backendPadding(0)
              .maskChildren()
        elif self.onPromptSubmitted != nil and self.matchingCommands().len > 0:
          b.node("chat-command-overlay"):
            commandOverlay = b.currentNodeIndex
            discard b.anchors(0, 0, 1, 1)
              .maxHeight(if b.backendType == UiBackendType.Terminal: 8 else: 200)
              .finishAnchors()
              .backendPadding(0)
              .maskChildren()
      b.layoutVertical("chat-composer"):
        self.renderActiveSubagents(b)
        if self.attachments.len > 0:
          b.node("chat-attachments"):
            discard b.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow)
              .flexWrap(FlexWrap).backendGap(4, 2).alignItems(FlexAlignCenter)
            var removeIndex = -1
            if self.thumbnails.len > 0:
              var live: seq[string]
              for item in self.attachments:
                if item.kind == PromptImage:
                  live.add item.thumbnailKey
              var stale: seq[string]
              for key in self.thumbnails.keys:
                if key notin live:
                  stale.add key
              for key in stale:
                self.thumbnails.del key
            for index, item in self.attachments:
              b.pushId(index.uint64)
              defer: b.popId()
              b.node("chat-attachment"):
                discard b.fit().flex(0, 0).flexLayout().flexDirection(FlexDirectionRow)
                  .backendGap(4).alignItems(FlexAlignCenter)
                if item.kind == PromptImage and b.backendType != UiBackendType.Terminal:
                  self.renderAttachmentThumbnail(b, item)
                let kb = max(1, (item.sizeBytes + 1023) div 1024)
                b.node:
                  discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText))
                    .text((if item.kind == PromptImage: "[image] " else: "[file] ") &
                      item.name & " (" & $kb & " KB)")
                let removeNode = b.nodes.len
                if b.button("x"):
                  removeIndex = index
                b.withParent(removeNode):
                  discard b.semanticLabel("Remove " & item.name)
            if removeIndex >= 0:
              self.attachments.delete removeIndex
              self.markDirty()
        elif self.thumbnails.len > 0:
          self.thumbnails.clear()
        self.chatInputPanel(b)
        discard b.backendGap(4).backendPadding(8, 0)
        if self.selectionReference.len > 0 and b.button(self.selectionLabel):
          self.addSelectionReference()
        b.node:
          discard b.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow).backendGap(4)
            .alignItems(FlexAlignCenter).alignContent(FlexContentStart)
          var submitted = false
          b.node:
            discard b.fitY().flex(1, 1, 0)
            let input = b.frameCtx.input
            let matches = self.matchingCommands()
            let restoreCommandFocus = self.commandPromptFocused and matches.len > 0 and
                self.overlayInteractions().len == 0 and input.modsDown == {} and
                KeyTab in input.keysPressed and b.wasFocusChangedByKeyboard()
            if restoreCommandFocus:
              b.focusedNode = self.promptNodeId
            let commandFocus = b.focusedNode == self.promptNodeId and
              self.promptNodeId != noneNodeId() and matches.len > 0 and
              self.overlayInteractions().len == 0 and input.modsDown == {}
            let commandKey = commandFocus and
              (KeyUp in input.keysPressed or KeyUp in input.keysRepeated or
               KeyDown in input.keysPressed or KeyDown in input.keysRepeated or
               KeyTab in input.keysPressed or KeyEnter in input.keysPressed or
               KeyEscape in input.keysPressed)
            if commandKey:
              if KeyEscape in input.keysPressed:
                self.commandDismissed = true
              elif KeyUp in input.keysPressed or KeyUp in input.keysRepeated:
                self.commandSelection = (self.commandSelection + matches.len - 1) mod matches.len
              elif KeyDown in input.keysPressed or KeyDown in input.keysRepeated:
                self.commandSelection = (self.commandSelection + 1) mod matches.len
              else:
                self.insertCommand(matches[clamp(self.commandSelection, 0, matches.high)])
              if KeyUp in input.keysPressed or KeyUp in input.keysRepeated or
                  KeyDown in input.keysPressed or KeyDown in input.keysRepeated:
                self.commandFollowSelection = true
              self.markDirty()
              for key in [KeyUp, KeyDown, KeyTab, KeyEnter, KeyEscape]:
                b.frameCtx.input.keysPressed.excl key
                b.frameCtx.input.keysRepeated.excl key
              b.frameCtx.input.textInput = ""
            let navigate = b.focusedNode == self.promptNodeId and
              self.promptNodeId != noneNodeId() and ModControl in input.modsDown and
              (KeyUp in input.keysPressed or KeyUp in input.keysRepeated or
                KeyDown in input.keysPressed or KeyDown in input.keysRepeated)
            if navigate:
              self.navigatePromptHistory(KeyUp in input.keysPressed or KeyUp in input.keysRepeated)
              b.frameCtx.input.keysPressed.excl KeyUp
              b.frameCtx.input.keysPressed.excl KeyDown
              b.frameCtx.input.keysRepeated.excl KeyUp
              b.frameCtx.input.keysRepeated.excl KeyDown
            let fieldIndex = b.nodes.len
            let paste = b.focusedNode == self.promptNodeId and
              self.promptNodeId != noneNodeId() and KeyV in input.keysPressed and
              (ModControl in input.modsDown or ModSuper in input.modsDown) and
              self.onPromptSubmitted != nil
            if paste and self.pasteClipboardFiles(b):
              b.frameCtx.input.keysPressed.excl KeyV
            submitted = b.textBox(self.draft, "Send a prompt...",
              flags = {TextBoxWrap, TextBoxFillX, TextBoxFitY},
              enterBehavior = TextBoxEnterBehavior.Submit) == TextBoxResult.Submitted
            self.promptNodeId = b.nodes[fieldIndex].id
            self.promptStorage = b.getOrCreateTextBoxStorage(b.nodes[fieldIndex].addr)
            if restoreCommandFocus:
              discard b.requestFocus(self.promptNodeId)
            self.commandPromptFocused = b.focusedNode == self.promptNodeId
            if navigate:
              b.frameCtx.input = input
            b.withParent(fieldIndex):
              discard b.fitX(false).fillX().maskChildren()
          const sendSvg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\">" &
            "<path fill=\"none\" stroke=\"white\" stroke-width=\"2\" " &
            "stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"M12 20 V4 M5 11 L12 4 L19 11\"/></svg>"
          const cancelSvg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\">" &
            "<rect x=\"5\" y=\"5\" width=\"14\" height=\"14\" rx=\"2\" fill=\"white\"/></svg>"
          if self.onPromptSubmitted != nil and
              (b.chatComposerButton("Send", sendSvg, "↑") or submitted):
            self.submitPrompt(b)
          if self.cancelAvailable and self.onCancelRequested != nil and
              b.chatComposerButton("Cancel", cancelSvg, "■"):
            b.enqueueNextFrame(proc() = self.requestCancel())
            self.markDirty()
        let contextText = self.usage.contextLabel()
        let creditText = self.usage.creditLabel()
        var configHasModel = false
        for config in self.usage.configOptions:
          if (config.category == "model" or config.id == "model") and config.kind == "select":
            configHasModel = true
            break
        if contextText.len > 0 or creditText.len > 0 or self.usage.model.len > 0 or
            self.usage.configOptions.len > 0 or self.usage.modes.len > 0:
          b.node:
            b.debugName("chat-usage")
            discard b.fillX().fitY().flexLayout().flexDirection(FlexDirectionRow).backendGap(12)
              .flexWrap(FlexWrap)
              .alignItems(FlexAlignCenter).alignContent(FlexContentStart)
            if contextText.len > 0:
              b.node:
                b.debugName("chat-usage-context")
                discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText)).text(contextText)
            if creditText.len > 0:
              b.node:
                b.debugName("chat-usage-credits")
                discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText)).text(creditText)
            if self.usage.model.len > 0 and not configHasModel:
              if self.usage.models.len > 1 and self.onModelSelected != nil:
                var choices: seq[ChatConfigChoice]
                for model in self.usage.models:
                  choices.add ChatConfigChoice(value: model.id, name: model.name)
                self.renderConfigSelector(b, "model", self.usage.model,
                  self.usage.modelId, choices)
              else:
                b.node:
                  b.debugName("chat-usage-model")
                  discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText))
                    .text(self.usage.model)
            for config in self.usage.configOptions:
              if config.kind notin ["select", "boolean"]:
                continue
              var current = config.currentValue
              for choice in config.choices:
                if choice.value == current and choice.name.len > 0:
                  current = choice.name
                  break
              let label = (if config.name.len > 0: config.name else: config.id) & ": " & current
              if config.choices.len > 0 and self.onConfigSelected != nil:
                self.renderConfigSelector(b, "config:" & config.id, label,
                  config.currentValue, config.choices, config.id)
              else:
                b.node:
                  b.debugName("chat-config-value")
                  discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText)).text(label)
            if not self.usage.hasConfigOptions and self.usage.modes.len > 0:
              var current = self.usage.currentMode
              for mode in self.usage.modes:
                if mode.value == current and mode.name.len > 0:
                  current = mode.name
                  break
              if self.onModeSelected != nil:
                self.renderConfigSelector(b, "mode", "Mode: " & current,
                  self.usage.currentMode, self.usage.modes)
              else:
                b.node:
                  b.debugName("chat-mode-value")
                  discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText))
                    .text("Mode: " & current)
      # The wrapped prompt reflows the list during its deferred build.
      if interactionOverlay >= 0:
        b.withParent(interactionOverlay):
          discard b.deferBuild(buildInteractionOverlay, cast[int](self))
      elif commandOverlay >= 0:
        b.withParent(commandOverlay):
          discard b.deferBuild(buildCommandOverlay, cast[int](self))

  proc chatSessionAction(b: var UiBuilder, label: string): bool =
    b.node:
      b.debugName("chat-session-action")
      discard b.fit().textStyleIndex(int(UiStyleIndexDefaultText))
        .cornerRadius(4).noChildHover()
        .focusable({FocusTabStop, FocusActivatable})
        .semanticRole(SemanticButton).semanticLabel(label)
      if b.wasHovered() or b.isFocused():
        discard b.fillBackground().styleIndex(UiStyleIndexButtonHover)
      discard b.backendPadding(8, 0)
        .paddingY(if b.backendType == UiBackendType.Terminal: 0 else: 2).text(label)
      result = b.wasClicked() or b.wasFocusActivated()
      if result:
        b.requestFocus()
      discard b.focusHighlight()

  const SessionRefreshIcon = smallIconSvg("M3 12 A9 9 0 0 1 12 3 A9.75 9.75 0 0 1 18.74 5.74 L21 8 M21 3 V8 H16 M21 12 A9 9 0 0 1 12 21 A9.75 9.75 0 0 1 5.26 18.26 L3 16 M8 16 H3 V21")

  type
    ChatSessionNodeKind = enum
      csNotice, csProvider, csSession, csMessage, csMore

    # Item of the session tree. The key is unique among siblings.
    ChatSessionItem = object
      kind: ChatSessionNodeKind
      key: string
      label: string
      isError: bool
      provider: ChatSessionProvider
      session: ChatSessionEntry

    ChatSessionTreeState = ref object of RootObj
      tree: TreeView[ChatSessionItem]

  const FieldTitle = 0.MatchField

  proc providerKey(providerId, source: string): string =
    if providerId.len > 0: providerId else: source

  proc sessionItemKey(item: ChatSessionItem): string = item.key

  proc sessionItemCanExpand(item: ChatSessionItem): bool = item.kind == csProvider

  proc buildSessionTree(self: ChatHistoryView): ItemTree[ChatSessionItem] =
    var root = TreeBuilder[ChatSessionItem]()
    if self.sessionCreationNotice.len > 0:
      root.add ChatSessionItem(kind: csNotice, key: "notice:creation",
        label: self.sessionCreationNotice)
    if self.sessionsLoading:
      root.add ChatSessionItem(kind: csNotice, key: "notice:loading",
        label: "Loading sessions...")

    var providers = self.sessionProviders
    var known = initHashSet[string]()
    for provider in providers:
      known.incl provider.id
    for session in self.sessions:
      let id = providerKey(session.providerId, session.source)
      if id notin known:
        known.incl id
        providers.add ChatSessionProvider(id: id, label: session.source,
          connected: true)
    for error in self.sessionErrors:
      let id = providerKey(error.providerId, error.source)
      if id notin known:
        known.incl id
        providers.add ChatSessionProvider(id: id, label: error.source,
          connected: true)
    providers.sort(proc(a, b: ChatSessionProvider): int =
      result = cmpIgnoreCase(a.label, b.label)
      if result == 0:
        result = cmp(a.id, b.id))

    for provider in providers:
      let providerKeyStr = "provider:" & provider.id
      var children = TreeBuilder[ChatSessionItem]()
      for index, error in self.sessionErrors:
        if providerKey(error.providerId, error.source) == provider.id:
          children.add ChatSessionItem(kind: csMessage,
            key: providerKeyStr & "/error:" & $index, label: error.message, isError: true)
      for session in self.sessions:
        if providerKey(session.providerId, session.source) == provider.id:
          children.add ChatSessionItem(kind: csSession,
            key: providerKeyStr & "/session:" & session.id,
            label: session.title.splitWhitespace().join(" "), session: session)
      let index = root.add ChatSessionItem(kind: csProvider, key: providerKeyStr,
        label: provider.label, provider: provider)
      let childTree = children.build()
      if childTree.len > 0:
        root.addChild(index, childTree)

    if not self.sessionsLoading and providers.len == 0:
      root.add ChatSessionItem(kind: csNotice, key: "notice:empty",
        label: "No sessions are available.")
    if self.sessionsHaveMore and self.onSessionsRequested != nil:
      root.add ChatSessionItem(kind: csMore, key: "more")
    root.build()

  proc autoExpandSessionNode(self: ChatHistoryView, b: var UiBuilder, row: TreeViewRow) =
    # The tree table keeps a single pending expansion, so request one node per frame.
    if row.key notin self.sessionTreeAutoExpanded and not self.sessionTreeExpandRequested:
      self.sessionTreeExpandRequested = true
      self.sessionTreeAutoExpanded.incl row.key
      discard b.requestTreeTableExpand(row.cursor)
      self.markDirty()

  proc renderSessionProviderRow(self: ChatHistoryView, b: var UiBuilder, item: ChatSessionItem,
      row: TreeViewRow) =
    let cursor = row.cursor
    let provider = item.provider
    let providerLabel: string = provider.label
    self.autoExpandSessionNode(b, row)
    b.layoutVertical("chat-session-provider"):
      discard b.fitY().backendGap(3)
      var buttonClicked = false
      b.node("chat-session-provider-header"):
        discard b.fillX().fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(2)
        let headerClicked = b.wasClicked(includeChildren = true)
        b.node:
          discard b.fitY().flex(1, 1, 0).maskChildren()
            .textStyleIndex(int(UiStyleIndexDefaultText))
          discard b.text(providerLabel)
        if provider.connected and self.onProviderSessionsRequested != nil:
          if b.smallIconButton("Refresh sessions", SessionRefreshIcon, "⟳"):
            buttonClicked = true
            self.sessionCreationNotice = ""
            self.sessionTreeDirty = true
            let callback = self.onProviderSessionsRequested
            let providerId = provider.id
            b.enqueueNextFrame(proc() = callback(self, providerId))
        if headerClicked and not buttonClicked:
          discard b.requestTreeTableToggle(cursor)

      if not provider.connected:
        if self.onSessionProviderStartRequested != nil and b.chatSessionAction("Start"):
          let callback = self.onSessionProviderStartRequested
          let providerId = provider.id
          b.enqueueNextFrame(proc() = callback(self, providerId))
      elif provider.canCreate and self.onSessionCreateRequested != nil:
        if self.newSessionProvider != provider.id:
          if b.chatSessionAction("New session"):
            self.newSessionProvider = provider.id
            self.newSessionError = ""
            self.markDirty()
        else:
          b.chatText("Working directory (absolute path)", UiStyleIndexMutedText)
          b.node:
            discard b.fillX().fitY()
            let fieldIndex = b.nodes.len
            discard b.textField(self.newSessionLocation, "Absolute working directory")
            let fieldId = b.nodes[fieldIndex].id
            # The tree row focuses itself when clicked, which would steal focus from the field.
            if b.wasPressed(fieldId, includeChildren = true, indexHint = fieldIndex) or
                b.wasClicked(fieldId, includeChildren = true, indexHint = fieldIndex):
              discard b.requestFocus(fieldId)
            b.withParent(fieldIndex):
              discard b.fitX(false).fillX().maskChildren()
          if self.newSessionError.len > 0:
            b.chatText(self.newSessionError, UiStyleIndexErrorText)
          if not self.creatingSession and b.chatSessionAction("Create session"):
            let callback = self.onSessionCreateRequested
            let providerId = provider.id
            let location = self.newSessionLocation
            b.enqueueNextFrame(proc() = callback(self, providerId, location))
          if self.creatingSession:
            b.chatText("Creating session...", UiStyleIndexMutedText)
          if b.chatSessionAction(if self.creatingSession: "Stop waiting" else: "Cancel new session"):
            self.cancelSessionCreation()

  proc renderSessionEntryRow(self: ChatHistoryView, b: var UiBuilder, item: ChatSessionItem,
      row: TreeViewRow) =
    let session {.cursor.} = item.session
    let rowClicked = b.wasClicked(includeChildren = true)
    b.node("chat-session-entry"):
      discard b.fitY().flexLayout().alignItems(FlexAlignCenter).backendGap(8, 1)
      b.node:
        b.debugName("chat-session-title")
        discard b.fitY().flex(1, 1, 0).minWidth(0).maskChildren()
          .textStyleIndex(int(UiStyleIndexDefaultText))
          .text(item.label)
        let positions = row.matchPositions(FieldTitle)
        if positions.len > 0 and b.measureStyledText != nil:
          discard b.textRuns(matchRuns(item.label, positions,
            b.themeStyle(UiStyleIndexAccent)[].fillColor))
      if session.updatedAt > 0:
        b.node:
          b.debugName("chat-session-time")
          var color = b.themeTextStyle(UiStyleIndexMutedText).textColor
          color.a *= 0.7'f32
          discard b.fit().flex(0, 0).textStyleIndex(int(UiStyleIndexMutedText))
            .textColor(color)
            .text(fromUnix(session.updatedAt.int64).local.format("yyyy-MM-dd HH:mm"))
    if rowClicked and self.onSessionSelected != nil:
      let sessionId = session.id
      let callback = self.onSessionSelected
      b.enqueueNextFrame(proc() =
        self.cancelSessionCreation()
        self.showSessions = false
        self.markDirty()
        callback(self, sessionId))

  proc renderSessionItem(self: ChatHistoryView, b: var UiBuilder, item: ChatSessionItem,
      row: TreeViewRow) =
    case item.kind
    of csProvider: self.renderSessionProviderRow(b, item, row)
    of csSession: self.renderSessionEntryRow(b, item, row)
    of csNotice, csMessage:
      b.chatText(item.label, if item.isError: UiStyleIndexErrorText else: UiStyleIndexMutedText)
    of csMore:
      if b.chatSessionAction(if self.sessionsLoading: "Loading more..." else: "Load more"):
        if not self.sessionsLoading:
          let callback = self.onSessionsRequested
          b.enqueueNextFrame(proc() = callback(self, true))

  proc sessionTreeView(self: ChatHistoryView): TreeView[ChatSessionItem] =
    if self.sessionTreeState == nil:
      let view = self
      let tree = newTreeView[ChatSessionItem]("chat-session-tree-view",
        proc(b: var UiBuilder, item: ChatSessionItem, row: TreeViewRow) {.gcsafe, raises: [].} =
          {.cast(gcsafe).}:
            try:
              view.renderSessionItem(b, item, row)
            except Exception:
              discard,
        sessionItemKey, sessionItemCanExpand)
      tree.setMatcher(fuzzyMatcher[ChatSessionItem]([
        FuzzyField[ChatSessionItem](id: FieldTitle, weight: 1.0,
          text: proc(item: ChatSessionItem): string {.gcsafe, raises: [].} =
            if item.kind in {csSession, csProvider}: item.label else: "")]))
      tree.searchHint = "Search sessions..."
      tree.showOptions = false
      tree.options.columns = @[tableColumnFill()]
      tree.options.showIndentationLines = true
      tree.options.highlightHoveredRow = true
      tree.options.expandCollapseButtons = false
      tree.options.indentationStep = 12.0'f32
      tree.setFilterOptions(FilterOptions(scope: AllNodes, display: WithParents,
        sort: PerNodeSort, trackBest: 3))
      tree.onViewChanged = proc() {.gcsafe, raises: [].} = view.markDirty()
      self.sessionTreeState = ChatSessionTreeState(tree: tree)
      self.sessionTreeDirty = true
    ChatSessionTreeState(self.sessionTreeState).tree

  proc buildSessionEntries(self: ChatHistoryView, b: var UiBuilder) =
    prof("chatHistory.buildSessionEntries")
    let tree = self.sessionTreeView()
    self.sessionTreeExpandRequested = false
    if self.sessionTreeDirty:
      self.sessionTreeDirty = false
      tree.setTree(self.buildSessionTree())
    b.build(tree)

  proc buildSessionList(self: ChatHistoryView, b: var UiBuilder) =
    self.interactionInputNodes.setLen(0)
    self.interactionInputSessionList = true
    self.notifyNewInteractions()
    if not self.sessionListRequested and self.onSessionsRequested != nil:
      self.sessionListRequested = true
      let callback = self.onSessionsRequested
      b.enqueueNextFrame(proc() = callback(self, false))
    b.node("chat-session-list"):
      discard b.fill()
      b.layoutVertical("chat-session-tree"):
        discard b.fillX().fillY()
        self.buildSessionEntries(b)
      if self.overlayInteractions().len > 0:
        b.node("chat-interaction-overlay"):
          discard b.anchors(0, 0, 1, 1)
            .maxHeight(if b.backendType == UiBackendType.Terminal: 8 else: 200)
            .finishAnchors().fillBackground().styleIndex(UiStyleIndexHeader)
            .backendPadding(0).maskChildren()
          discard b.deferBuild(buildInteractionOverlay, cast[int](self))

  proc buildChatHeader(self: ChatHistoryView, b: var UiBuilder) =
    discard b.flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignCenter)
    const backSvg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 24 24\">" &
      "<path fill=\"none\" stroke=\"white\" stroke-width=\"2\" " &
      "stroke-linecap=\"round\" stroke-linejoin=\"round\" d=\"M20 12 H4 M11 5 L4 12 L11 19\"/></svg>"
    if b.chatComposerButton("Sessions", backSvg, "←"):
      if self.showSessions:
        self.cancelSessionCreation()
      self.showSessions = not self.showSessions
      self.markDirty()
      if self.showSessions and self.onSessionsRequested != nil:
        self.sessionListRequested = true
        let callback = self.onSessionsRequested
        b.enqueueNextFrame(proc() = callback(self, false))
      elif not self.showSessions and self.onSessionListClosed != nil:
        let callback = self.onSessionListClosed
        b.enqueueNextFrame(proc() = callback(self))
    self.buildChatStatus(b)

  proc renderChatHistory(self: ChatHistoryView, b: var UiBuilder) =
    let input = b.frameCtx.input
    let textInputFocused = b.focusedNode != noneNodeId() and
      ((not self.showSessions and b.focusedNode == self.promptNodeId) or
        (self.showSessions == self.interactionInputSessionList and
          b.focusedNode in self.interactionInputNodes))
    let keyInput = input.textInput.len > 0 or input.keysPressed != {} or
      input.keysRepeated != {} or input.keysReleased != {}
    let dirty = self.dirty or (textInputFocused and keyInput) or
      (markdownOwnsFocus(b.focusedNode) and keyInput) or
      (self.showSessions and b.focusedNode != noneNodeId() and
        (input.textInput.len > 0 or input.keysPressed != {} or
          input.keysRepeated != {} or input.keysReleased != {}))
    self.resetDirty()
    if self.onRendered != nil:
      self.onRendered(self)
    let layout = getServiceChecked(LayoutService)
    b.viewPanel("chat-history", self.active, true,
        getServiceChecked(ConfigService).runtime,
        ViewPanelOptions(cacheSubtree: true, cacheDirty: dirty)
          .withViewActions(layout, self)):
      self.buildChatHeader(b)
    do:
      self.interactionInputNodes.setLen(0)
      if self.showSessions:
        self.buildSessionList(b)
      else:
        self.buildChatContent(b)
      if b.wasClicked(includeChildren = true):
        layout.tryActivateView(self)

  proc chatHistorySaveState(self: ChatHistoryView): JsonNode =
    result = %*{"kind": "chat-history", "id": self.id.toJson}
    if self.managedByAgentChat:
      result["agentChat"] = %*{
        "providerId": self.sessionIdentity.providerId,
        "sessionId": self.sessionIdentity.sessionId,
        "location": self.sessionIdentity.location,
        "context": self.sessionIdentity.context}
      result["agentChat"]["providerName"] = %self.sessionIdentity.providerName
      result["agentChat"]["sessionName"] = %self.sessionIdentity.sessionName
    if self.sessionTreeState != nil:
      result["sessionTree"] = %*{
        "expansion": self.sessionTreeView().table.saveTreeExpansion(),
        "autoExpanded": self.sessionTreeAutoExpanded.saveTreeDefaults()}

  proc restoreSessionTree(view: ChatHistoryView, data: JsonNode) =
    try:
      if data.kind != JObject:
        raise newException(ValueError, "Session tree state must be an object")
      let expansion = if data.hasKey("expansion"):
        loadTreeExpansion(data["expansion"]) else: @[]
      let defaults = if data.hasKey("autoExpanded"):
        loadTreeDefaults(data["autoExpanded"]) else: initHashSet[string]()
      view.sessionTreeView().table.restoreExpansionState(expansion)
      view.sessionTreeAutoExpanded = defaults
    except CatchableError as e:
      log lvlError, "Failed to restore chat session tree state: ", e.msg

  proc restoreChatHistory(config: JsonNode): ChatHistoryView {.raises: [ValueError].} =
    result = ChatHistoryView.new()
    if config.hasKey("id"):
      result.mId = config["id"].jsonTo(Id)
    if config.hasKey("sessionTree"):
      result.restoreSessionTree(config["sessionTree"])
    if config.hasKey("agentChat"):
      let saved = config["agentChat"]
      if saved.kind != JObject:
        raise newException(ValueError, "Invalid agent chat session state")
      for key in ["providerId", "sessionId", "location", "context"]:
        if not saved.hasKey(key) or saved[key].kind != JString:
          raise newException(ValueError, "Invalid agent chat session identity")
      result.managedByAgentChat = true
      result.sessionIdentity = ChatSessionIdentity(
        providerId: saved["providerId"].getStr,
        sessionId: saved["sessionId"].getStr,
        location: saved["location"].getStr,
        context: saved["context"].getStr,
        providerName: saved{"providerName"}.getStr,
        sessionName: saved{"sessionName"}.getStr)
      if (result.sessionIdentity.providerId.len == 0) !=
          (result.sessionIdentity.sessionId.len == 0):
        raise newException(ValueError, "Incomplete agent chat session identity")

  proc chatHistoryNew(): ChatHistoryView =
    result = ChatHistoryView()
    result.promptHistory = ChatPromptHistory()
    result.initView()
    result.getEventHandlersImpl = proc(self: View,
        inject: Table[string, EventHandler]): seq[EventHandler] =
      let history = self.ChatHistoryView
      let platform = getServiceChecked(PlatformService).platform
      if history.showSessions and history.sessionTreeState != nil:
        let handlers = history.sessionTreeView().getEventHandlers(platform.nui.focusedNode)
        if handlers.len > 0:
          return handlers
      if platform.nui.focusedNode == noneNodeId() or
          ((history.showSessions or platform.nui.focusedNode != history.promptNodeId) and
            (history.showSessions != history.interactionInputSessionList or
              platform.nui.focusedNode notin history.interactionInputNodes)):
        return @[]
      if history.inputHandler == nil:
        let settings = ConfigStore.new("chat-history-input", "", settings = %%*{
          "input.chat-history.consume-all-input": true})
        let config = EventHandlerConfig(context: "chat-history", settings: settings)
        assignEventHandler(history.inputHandler, config):
          discard
      @[history.inputHandler]
    result.renderNuiImpl = proc(self: View, b: var UiBuilder) =
      self.ChatHistoryView.renderChatHistory(b)
    result.closeImpl = proc(self: View) =
      clearMarkdownStreams(self.id2)
    result.checkDirtyImpl = proc(self: View) =
      let history = self.ChatHistoryView
      history.updateTimer(epochTime())
      let layout = getService(LayoutService)
      if layout.isSome:
        self.ChatHistoryView.updateSelectionReference(layout.get)
    result.kindImpl = proc(self: View): string = "chat-history"
    result.descImpl = proc(self: View): string = self.display()
    result.displayImpl = proc(self: View): string = "Chat " & $self.id2
    result.copyImpl = proc(self: View): View = self.ChatHistoryView.copyChat()
    result.saveLayoutImpl = proc(self: View, discarded: HashSet[Id]): JsonNode =
      %*{"id": self.id.toJson}
    result.saveStateImpl = proc(self: View): JsonNode =
      self.ChatHistoryView.chatHistorySaveState()

  proc chatHistoryToggle(slot: string) =
    let layout = getServiceChecked(LayoutService)
    let view = getChatHistoryView()
    if layout.isViewVisible(view):
      layout.closeView(view, keepHidden = false, restoreHidden = false)
    else:
      let root = layout.rootLayout()
      let viewSlot = if slot != "":
        slot
      elif root of Layout and "small-right" in root.Layout.slots:
        "#small-right" else: ""
      layout.addView(view, slot = viewSlot, focus = true)

  proc chatHistoryNewView() =
    let layout = getServiceChecked(LayoutService)
    let current = getChatHistoryView()
    if layout.isViewVisible(current):
      layout.addView(ChatHistoryView.new(), focus = true)
    else:
      layout.addView(ChatHistoryView.new(), focus = true)

  proc chatHistorySessions() =
    let view = getChatHistoryView()
    view.showSessions = true
    if view.onSessionsRequested != nil:
      view.sessionListRequested = true
      view.onSessionsRequested(view, false)
    view.markDirty()
    getServiceChecked(LayoutService).showView(view, focus = true)

  proc chatHistoryAttachFile(path: string) =
    let view = getChatHistoryView()
    let error = view.chatHistoryAddAttachment(path)
    if error.len > 0:
      log lvlWarn, error
      view.notice = error
      view.markDirty()

  include generated/chat_history_commands

  proc init_module_chat_history*() {.cdecl, exportc, dynlib.} =
    let services = getServices()
    let view = ChatHistoryView.new()
    {.cast(gcsafe).}:
      gChatHistoryView = view
    services.getServiceChecked(LayoutService).addViewFactory "chat-history",
      proc(config: JsonNode): View {.raises: [ValueError].} =
        restoreChatHistory(config)
    registerCommands(services.getServiceChecked(CommandService))
