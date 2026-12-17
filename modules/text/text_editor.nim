import std/[strutils, sequtils, sugar, options, json, streams, strformat, tables, parseutils,
  deques, sets, algorithm, os]
import prof
import chroma
import scripting_api except DocumentEditor, TextDocumentEditor, AstDocumentEditor
from scripting_api as api import nil
import misc/[id, util, rect_utils, event, custom_logger, custom_async, fuzzy_matching, generational_seq, render_command]
import misc/[custom_unicode, delayed_task, myjsonutils, custom_regex, timer, response, rope_utils, rope_regex, jsonex, case_swap]
import misc/[diff, arena]
import platform
import document, document_editor, input_handler/input_handler, vmath, bumpy, text_document
import selector_popup/builder, register
import config_provider, service, layout/layout, vfs, vfs_service, command_service, toast
import core_settings
import move_database, event_service
import workspace
import previewer, finder
import vcs, treesitter/treesitter
import text/[overlay_map, tab_map, wrap_map, diff_map, display_map, snippet, indent, text_chunk_jobs]
import completion_provider_document, completion_provider_lsp, completion_provider_snippet, completion
import lisp
import view
import component, treesitter_component, config_component, decoration_component, inlay_hint_component, hover_component, command_component, snippet_component, text_component, contextline_component
import move_component
import text_editor_component
from nuigi import UiBuilder, UiColor, rgba, enqueueNextFrame, wasPressed, `==`
from nuigi/widgets/colorpicker import ColorPickerStorage, colorPicker
import command_line, file_previewer

import workspace_edit, search_component

import language_server except Range

import nimsumtree/[buffer, clock, static_array, rope]
from nimsumtree/sumtree as st import summaryType, itemSummary, Bias, mapOpt

export text_document, document_editor, id, Bias

{.push gcsafe.}
{.push raises: [].}

logCategory "texted"

type
  CodeActionKind {.pure.} = enum Command, CodeAction
  CodeActionOrCommand = object
    languageServerName: string
    selection: Selection
    case kind: CodeActionKind
    of CodeActionKind.Command:
      command: language_server.Command
    of CodeActionKind.CodeAction:
      action: language_server.CodeAction

type ColorOverlay = ref object
  document: TextDocument
  first, last: Anchor
  original: string
  kind: ColorType
  value: UiColor
  rendererId: CustomRendererId

type TextDocumentEditor* = ref object of DocumentEditor
  platform*: Platform
  editors*: DocumentEditorService
  layout*: LayoutService
  services*: Services
  vcs: VCSService
  events: EventHandlerService
  registers: Registers
  workspace: Workspace
  moveDatabase: MoveDatabase
  eventBus: EventService
  vfsService: VFSService
  vfs*: VFS
  commands*: CommandService
  configService*: ConfigService
  configChanged: bool = false

  textEditorComponent*: TextEditorComponent
  decorations*: DecorationComponent
  inlayHints: InlayHintComponent
  hoverComponent*: HoverComponent
  contextLineComponent*: ContextLineComponent
  commandComponent*: CommandComponent
  snippetComponent*: SnippetComponent
  searchComponent*: SearchComponent

  document*: TextDocument
  snapshot: BufferSnapshot
  selectionAnchors: seq[(Anchor, Anchor)]

  displayMap*: DisplayMap

  showDiff: bool = false
  diffTarget: string = ""
  diffEditor*: TextDocumentEditor ## Independent editor showing the old side of the diff.
  diffParent*: TextDocumentEditor ## Set on the diff editor, the editor it is the old side of.
  diffEditorActive*: bool ## Whether the diff editor is the active editor of the diff view.
  diffChanges*: Option[seq[LineMapping]]
  diffRevision: int = 0

  cursorsId*: Id
  completionsId*: Id
  signatureHelpId*: Id
  diagnosticsId*: Id
  overlayIdColorHighlight*: Option[int]
  colorPickerStorage*: ColorPickerStorage
  editedColor*: UiColor
  editedColorOverlay: ColorOverlay
  colorOverlays: seq[ColorOverlay]
  colorOverlayRequest: int
  colorPickerPressedFrame*: uint64 = uint64.high
  lastCursorLocationBounds*: Option[Rect]
  lastHoverLocationBounds*: Option[Rect]
  lastSignatureHelpLocationBounds*: Option[Rect]

  selectionsBeforeReload: Selections
  wasAtEndBeforeReload: bool = false

  cursorHistories*: seq[seq[Vec2]]

  defaultScrollBehaviour*: ScrollBehaviour = ScrollToMargin
  nextScrollBehaviour*: Option[ScrollBehaviour]
  defaultSnapBehaviour*: ScrollSnapBehaviour = MinDistanceOffscreen
  cursorVisible*: bool = true
  blinkCursor: bool = true
  blinkCursorTask: DelayedTask

  # auto insert closing parens
  lastAutoCloseText: string
  lastAutoCloseLocations: seq[Anchor]

  # signatureHelp
  showSignatureHelpTask: DelayedTask    # for showing signatureHelp info after a delay
  showSignatureHelp*: bool              # whether to show signatureHelp info in ui
  signatureHelpLocation*: Cursor        # where to show the signatureHelp info
  signatures*: seq[SignatureInformation]
  currentSignature*: int
  currentSignatureParam*: int

  lastDiagnosticsVersions: Table[string, int]
  codeActionsTask: DelayedTask
  codeActions: Table[string, Table[int, seq[CodeActionOrCommand]]] # LS name -> line -> code actions

  mEventHandlers: seq[EventHandler]
  eventHandlerOverrides: Table[string, proc(config: EventHandlerConfig): EventHandler {.gcsafe, raises: [].}]
  completionEventHandler: EventHandler
  tabStopEventHandler: EventHandler
  hoverEventHandler: EventHandler

  currentCenterCursor*: Cursor # Cursor representing the center of the screen
  currentCenterCursorRelativeYPos*: float # 0: top of screen, 1: bottom of screen

  lastRenderedChunks*: seq[tuple[range: Range[Point], displayRange: Range[DisplayPoint]]]
  lastTextAreaBounds*: Rect
  lastPressedMouseButton*: MouseButton
  dragStartSelection*: Selection

  completionMatchPositions*: Table[int, seq[int]] # Maps from completion index to char indices
                                                  # of matching chars
  completionMatchPositionsFutures*: Table[int, Future[seq[int]]] # Maps from completion index to char indices
                                                                 # of matching chars
  completionMatches*: seq[tuple[index: int, score: float]]
  completions*: seq[Completion]
  selectedCompletion*: int
  completionsBaseIndex*: int
  completionsScrollOffset*: float
  completionsDirty: bool
  completionEngine: CompletionEngine
  lastCompletionTrigger: (Global, Cursor)
  showCompletions*: bool
  scrollToCompletion*: Option[int]
  completionsDrawnInReverse*: bool = false

  lastEndDisplayPoint: DisplayPoint

  onBufferChangedHandle: Id
  textChangedHandle: Id
  onEditHandle: Id
  onEditHandle2: Id
  onRequestRerenderHandle: Id
  onDiffEditorDirtyHandle: Id
  loadedHandle: Id
  preLoadedHandle: Id
  savedHandle: Id
  textInsertedHandle: Id
  textDeletedHandle: Id
  languageServerAttachedHandle: Id
  onDiagnosticsHandle: Id
  onCompletionsUpdatedHandle: Id
  onFocusChangedHandle: Id

  customHeader*: string

  markdownPreview*: bool
  wrapCharWidth*: float32 ## Average character width used to compute the wrap column; 0 uses the platform's monospace width.
  markdownText*: string
  markdownTextRevision*: int = -1

  onModeChanged*: Event[tuple[removed: seq[string], added: seq[string]]]
  onSelectionsChanged*: Event[tuple[editor: TextDocumentEditor]]

  declarationRanges: seq[tuple[decl: Selection, name: Selection, value: string]]
  onDeclarationRangesUpdated*: Event[void]


  moveFallbacks: MoveFunction

type
  TextDocumentFactory* = ref object of DocumentFactory
  TextDocumentEditorFactory* = ref object of DocumentEditorFactory

proc newTextEditor*(document: TextDocument, services: Services, initialSettings: JsonNodeEx): TextDocumentEditor
proc textEditorGetStateJson*(self: DocumentEditor): JsonNode
proc textEditorRestoreStateJson*(self: DocumentEditor, state: JsonNode) {.gcsafe, raises: [].}
proc textEditorDeinit*(self: DocumentEditor) {.gcsafe, raises: [].}

proc handleDocumentChanged*(self: TextDocumentEditor)

proc canOpenFile*(self: TextDocumentFactory, path: string): bool =
  return true

proc createDocument*(self: TextDocumentFactory, services: Services, path: string, load: bool, options: JsonNodeEx = nil, id = Id.none): Document =
  var createLanguageServer = true
  var language = string.none
  var initialSettings: JsonNodeEx = newJexObject()
  if options != nil and options.kind == JObject:
    try:
      if options.hasKey("createLanguageServer"):
        createLanguageServer = options["createLanguageServer"].jsonTo(bool)
      if options.hasKey("language"):
        language = options["language"].jsonTo(Option[string])
      if options.hasKey("settings"):
        initialSettings = options["settings"]
        if initialSettings.kind != JObject:
          log lvlError, &"createTextEditor: 'settings' must be an object"
          initialSettings = newJexObject()
    except CatchableError:
      discard # todo
  let document = newTextDocument(services, path, app=false, language=language, load=load, createLanguageServer=createLanguageServer, id = id, initialSettings = initialSettings)
  if options != nil and options.kind == JObject:
    try:
      if options.hasKey("staged"):
        document.staged = options["staged"].jsonTo(bool)
      if options.hasKey("usage"):
        document.usage = options["usage"].jsonTo(string)
    except CatchableError:
      discard # todo

  return document

proc canEditDocument*(self: TextDocumentEditorFactory, document: Document, options: JsonNodeEx = nil): bool =
  return document of TextDocument

proc createEditor*(self: TextDocumentEditorFactory, services: Services, document: Document, options: JsonNodeEx = nil): DocumentEditor =
  var initialSettings: JsonNodeEx = newJexObject()
  if options != nil and options.kind == JObject and options.hasKey("settings"):
    initialSettings = options["settings"]
    if initialSettings.kind != JObject:
      log lvlError, &"createTextEditor: 'settings' must be an object"
      initialSettings = newJexObject()
  let textEditor = newTextEditor(document.TextDocument, services, initialSettings)
  if options != nil and options.kind == JObject:
    try:
      if options.hasKey("usage"):
        textEditor.usage = options["usage"].jsonTo(string)
    except CatchableError:
      discard # todo
  return textEditor

var allTextEditors*: seq[TextDocumentEditor] = @[]

proc textEditorGetMemoryStats(self: DocumentEditor): JsonNode {.gcsafe, raises: [].} =
  let self = self.TextDocumentEditor
  try:
    var temp = 0
    for s in self.completionMatchPositions.values:
      temp += s.len
    result = %*{
      "Filename": self.document.filename,
      "Search Query": self.searchComponent.searchQuery,
      "Search Results": self.searchComponent.searchResults.len,
      "Overlay map": st.stats(self.displayMap.overlay.snapshot.map),
      "Wrap map": st.stats(self.displayMap.diffMap.snapshot.map),
      "Diff map": st.stats(self.displayMap.wrapMap.snapshot.map),

      "Completion Match Positions": %*{
        "num": self.completionMatchPositions.len,
        "bytes": temp,
      },
      "Completion Matches": self.completionMatches.len,

      "Completions": self.completions.len,
    }
  except:
    return newJObject()

proc handleInput(self: TextDocumentEditor, input: string, record: bool): EventResponse
proc showCompletionWindow(self: TextDocumentEditor)
proc updateCompletionsFromEngine(self: TextDocumentEditor)
proc hideCompletions*(self: TextDocumentEditor)
proc getSelectionForMove*(self: TextDocumentEditor, cursor: Cursor, move: string, count: int = 0, includeEol: bool = true): Selection
proc extendSelectionWithMove*(self: TextDocumentEditor, selection: Selection, move: string, count: int = 0): Selection
proc updateTargetColumn*(self: TextDocumentEditor, cursor: SelectionCursor = Last)
proc visibleTextRange*(self: TextDocumentEditor, buffer: int = 0): Selection
proc centerCursor*(self: TextDocumentEditor, cursor: SelectionCursor = SelectionCursor.Config, snap: bool = false)
proc centerCursor*(self: TextDocumentEditor, cursor: Cursor, relativePosition: float = 0.5, snap: bool = false)
proc getContextWithMode*(self: TextDocumentEditor, context: string): string
proc scrollToCursor*(self: TextDocumentEditor, cursor: SelectionCursor = SelectionCursor.Config, margin: Option[float] = float.none, scrollBehaviour: Option[ScrollBehaviour] = ScrollBehaviour.none, relativePosition: float = 0.5)
proc getFileName*(self: TextDocumentEditor): string
proc closeDiff*(self: TextDocumentEditor)
proc numDisplayLines*(self: TextDocumentEditor): int
proc doMoveCursorColumn(self: TextDocumentEditor, cursor: Cursor, offset: int, wrap: bool = true, includeAfter: bool = true): Cursor
proc addNextCheckpoint*(self: TextDocumentEditor, checkpoint: string)
proc setDefaultMode*(self: TextDocumentEditor, forceNotify: bool = false)

proc handleLanguageServerAttached(self: TextDocumentEditor, document: TextDocument, languageServer: LanguageServer)
proc handleDiagnosticsChanged(self: TextDocumentEditor, document: TextDocument, languageServer: LanguageServer)
proc handleEdits(self: TextDocumentEditor, edits: openArray[tuple[old, new: Selection]])
proc handleTextDocumentTextChanged(self: TextDocumentEditor)
proc handleTextDocumentBufferChanged(self: TextDocumentEditor, document: TextDocument)
proc handleTextDocumentLoaded(self: TextDocumentEditor, changes: seq[Selection])
proc handleTextDocumentPreLoaded(self: TextDocumentEditor)
proc handleTextDocumentSaved(self: TextDocumentEditor)
proc handleCompletionsUpdated(self: TextDocumentEditor)
proc handleWrapMapUpdated(self: TextDocumentEditor, wrapMap: WrapMap, old: WrapMapSnapshot)
proc handleDisplayMapUpdated(self: TextDocumentEditor, displayMap: DisplayMap, old: DisplayMapSnapshot)
proc updateColorOverlays(self: TextDocumentEditor) {.async.}
proc showSignatureHelpForDelayed*(self: TextDocumentEditor, cursor: Cursor)
proc hideSignatureHelp*(self: TextDocumentEditor)

proc diffDocument*(self: TextDocumentEditor): TextDocument =
  if self.diffEditor == nil: nil else: self.diffEditor.document

proc diffDisplayMap*(self: TextDocumentEditor): DisplayMap =
  if self.diffEditor == nil: nil else: self.diffEditor.displayMap

proc diffMain*(self: TextDocumentEditor): TextDocumentEditor =
  ## The editor owning the diff state, which is the editor itself unless this is the diff side editor.
  if self.diffParent != nil: self.diffParent else: self

proc isDiffSide*(self: TextDocumentEditor): bool = self.diffParent != nil

proc activeDiffEditor*(self: TextDocumentEditor): TextDocumentEditor =
  ## The editor of a diff view which currently receives input.
  if self.diffEditor != nil and self.diffEditorActive: self.diffEditor else: self

template withoutScrollRequest(self: TextDocumentEditor, body: untyped): untyped =
  ## Run `body` while ignoring scroll requests (e.g. when selections only move
  ## along with external edits).
  let tec = self.textEditorComponent
  if tec != nil:
    inc tec.suppressScrollRequests
  try:
    body
  finally:
    if tec != nil:
      dec tec.suppressScrollRequests
proc showSignatureHelp*(self: TextDocumentEditor)
proc getSelectionsForMove*(self: TextDocumentEditor, selections: openArray[Selection], move: string, count: int = 0, includeEol: bool = true, wrap: bool = true, options: JsonNode = nil): seq[Selection]

proc debug*(self: TextDocumentEditor): string =
  return &"TE({self.id}, '{self.usage}', '{self.getFileName()}')"

proc clampCursor*(self: TextDocumentEditor, cursor: Cursor, includeAfter: bool = true): Cursor =
  self.document.clampCursor(cursor, includeAfter)

proc clampSelection*(self: TextDocumentEditor, selection: Selection, includeAfter: bool = true
    ): Selection =
  self.document.clampSelection(selection, includeAfter)

proc clampAndMergeSelections*(self: TextDocumentEditor, selections: openArray[Selection]): Selections =
  self.document.clampAndMergeSelections(selections)

proc selectionsInternal(self: TextDocumentEditor): Selections =
  # todo: remove this to avoid copies
  self.textEditorComponent.selections.mapIt(it.toSelection)

proc selections*(self: TextDocumentEditor): Selections =
  self.selectionsInternal

proc selection*(self: TextDocumentEditor): Selection =
  assert self.selectionsInternal.len > 0, "[selection] Empty selection"
  self.selectionsInternal[self.selectionsInternal.high]

proc `selections=`*(self: TextDocumentEditor, selections: Selections, addToHistory: Option[bool] = bool.none) =
  var selections = self.clampAndMergeSelections(selections)
  if selections.len == 0:
    log lvlWarn, "Trying to set empty selections, not allowed"
    return

  self.textEditorComponent.setSelections(selections.mapIt(it.toRange), addToHistory)

proc handleSelectionsChanged(self: TextDocumentEditor, old: openArray[Range[Point]]) =
  self.cursorVisible = true

  var changedLine = false
  if old.len != self.selectionsInternal.len:
    changedLine = true
  else:
    for i in 0..<self.selectionsInternal.len:
      if old[i].b.row.int != self.selectionsInternal[i].last.line or
          old[i].a.row.int != self.selectionsInternal[i].first.line:
        changedLine = true

  let snapshot {.cursor.} = self.document.buffer.snapshot
  self.selectionAnchors = self.selectionsInternal.mapIt (snapshot.anchorAfter(it.first.toPoint), snapshot.anchorBefore(it.last.toPoint))

  if self.blinkCursorTask.isNotNil and self.active:
    self.blinkCursorTask.reschedule()

  if self.completionEngine.isNotNil:
    self.completionEngine.setCurrentLocations(self.selectionsInternal)

  self.hoverComponent.clearOverlayViews()
  self.hoverComponent.clearHoverView()
  self.hoverComponent.showHover = false
  if self.showSignatureHelp:
    if changedLine:
      self.hideSignatureHelp()
    else:
      self.showSignatureHelpForDelayed(self.selection.last)
  self.hideCompletions()
  self.searchComponent.updateMatchingWordHighlight()
  if self.searchComponent.useMoveSearch and self.searchComponent.searchQuery != "":
    self.searchComponent.updateSearchResults()
  # self.document.addNextCheckpoint("move")

  self.onSelectionsChanged.invoke (self,)

  self.textEditorComponent.requestNuiScrollTo(self.selection.last.toPoint, center = false)

  # echo self.displayMap.visualLineRange(self.displayMap.toWrapPoint(self.selection.last.toPoint), Bias.Right)
  # echo self.displayMap.wrapMap.snapshot.lineLength(self.displayMap.toWrapPoint(self.selection.last.toPoint))
  self.markDirty()

proc `selection=`*(self: TextDocumentEditor, selection: Selection) =
  self.selections = @[selection]

proc `targetSelection=`*(self: TextDocumentEditor, selection: Selection) =
  self.textEditorComponent.setTargetSelection selection.toRange
  self.updateTargetColumn(Last)

proc clampSelection*(self: TextDocumentEditor) =
  self.selections = self.clampAndMergeSelections(self.selectionsInternal)
  self.markDirty()

proc useInclusiveSelections*(self: TextDocumentEditor): bool =
  self.config.getTextInclusiveSelection()

proc startBlinkCursorTask(self: TextDocumentEditor) =
  if not self.blinkCursor or not self.config.getTextCursorBlink(true):
    self.cursorVisible = true
    return

  if self.blinkCursorTask.isNil:
    self.blinkCursorTask = startDelayed(500, repeat=true):
      if not self.active or not self.platform.focused:
        self.cursorVisible = true
        self.markDirty()
        self.blinkCursorTask.pause()
        return
      self.cursorVisible = not self.cursorVisible
      self.markDirty()
  else:
    self.blinkCursorTask.reschedule()

proc clearDocument*(self: TextDocumentEditor) =
  inc self.colorOverlayRequest
  for overlay in self.colorOverlays:
    self.decorations.removeCustomRenderer(overlay.rendererId)
  self.colorOverlays.setLen(0)
  self.editedColorOverlay = nil
  if self.colorPickerStorage != nil:
    self.colorPickerStorage.open = false
    self.colorPickerStorage.openPrev = false
  if self.overlayIdColorHighlight.isSome:
    self.displayMap.overlay.releaseId(self.overlayIdColorHighlight.get)
    self.overlayIdColorHighlight = int.none
  self.closeDiff()
  if self.document.isNotNil:
    # log lvlInfo, &"[clearDocument] ({self.id}): '{self.document.filename}'"
    self.document.onBufferChanged.unsubscribe(self.onBufferChangedHandle)
    self.document.onEdit.unsubscribe(self.onEditHandle)
    self.document.textComponent.onEdit.unsubscribe(self.onEditHandle2)
    self.document.textChanged.unsubscribe(self.textChangedHandle)
    self.document.onRequestRerender.unsubscribe(self.onRequestRerenderHandle)
    self.document.onLoaded.unsubscribe(self.loadedHandle)
    self.document.onPreLoaded.unsubscribe(self.preLoadedHandle)
    self.document.onSaved.unsubscribe(self.savedHandle)
    self.document.onLanguageServerAttached.unsubscribe(self.languageServerAttachedHandle)
    self.document.onDiagnostics.unsubscribe(self.onDiagnosticsHandle)

    let document = self.document
    self.document = nil
    self.currentDocument = nil

    self.textEditorComponent.setDocument(nil)
    self.decorations.clear()
    self.hoverComponent.clearOverlayViews()
    self.hoverComponent.clearHoverView()
    self.hoverComponent.showHover = false
    self.showSignatureHelp = false
    self.snippetComponent.currentSnippetData = SnippetData.none
    self.onDocumentChanged.invoke((document.Document,))

    self.editors.tryCloseDocument(document)

proc textEditorSetDocument(self: DocumentEditor, document: Document) {.gcsafe, raises: [].} =
  let self = self.TextDocumentEditor
  assert document.isNotNil
  if not (document of TextDocument):
    return

  let document = document.TextDocument

  if document == self.document:
    return

  let oldDocument = self.document
  # logScope lvlInfo, &"[setDocument] ({self.id}): '{document.filename}'"

  if self.completionEngine.isNotNil:
    self.completionEngine.onCompletionsUpdated.unsubscribe(self.onCompletionsUpdatedHandle)

  self.clearDocument()
  self.document = document
  self.currentDocument = document
  self.textEditorComponent.setDocument(document)
  self.snapshot = document.buffer.snapshot.clone()
  self.displayMap.setBuffer(self.snapshot.clone())
  self.config.setParent(self.document.config)

  self.onEditHandle = document.onEdit.subscribe (arg: tuple[document: TextDocument, edits: seq[tuple[old, new: Selection]]]) =>
    self.handleEdits(arg.edits)

  self.onEditHandle2 = document.textComponent.onEdit.subscribe (args: tuple[oldText: Rope, patch: Patch[Point]]) =>
    self.textEditorComponent.onEdit.invoke(args)

  self.textChangedHandle = document.textChanged.subscribe (_: TextDocument) =>
    self.handleTextDocumentTextChanged()

  self.onBufferChangedHandle = document.onBufferChanged.subscribe (arg: tuple[document: TextDocument]) =>
    self.handleTextDocumentBufferChanged(arg.document)

  self.onRequestRerenderHandle = document.onRequestRerender.subscribe () =>
    self.markDirty()

  self.loadedHandle = document.onLoaded.subscribe (args: tuple[document: TextDocument, changed: seq[Selection]]) => (block:
      if self.isNil or self.document.isNil:
        return
      self.handleTextDocumentLoaded(args.changed)
  )

  self.preLoadedHandle = document.onPreLoaded.subscribe (_: TextDocument) => (block:
      if self.isNil or self.document.isNil:
        return
      self.handleTextDocumentPreLoaded()
  )

  self.savedHandle = document.onSaved.subscribe () =>
    self.handleTextDocumentSaved()

  self.languageServerAttachedHandle = document.onLanguageServerAttached.subscribe (
      arg: tuple[document: TextDocument, languageServer: LanguageServer]) =>
    self.handleLanguageServerAttached(arg.document, arg.languageServer)

  self.onDiagnosticsHandle = document.onDiagnostics.subscribe (
      arg: tuple[document: TextDocument, languageServer: LanguageServer]) =>
    self.handleDiagnosticsChanged(arg.document, arg.languageServer)

  self.completionEngine = CompletionEngine()
  self.onCompletionsUpdatedHandle = self.completionEngine.onCompletionsUpdated.subscribe () =>
    self.handleCompletionsUpdated()

  if self.document.getLanguageServer().getSome(ls):
    self.handleLanguageServerAttached(self.document, ls)

  if self.document.createLanguageServer:
    if self.config.get("text.completion.snippet.enable", true):
      self.completionEngine.addProvider newCompletionProviderSnippet(self.config, self.document)
        .withMergeStrategy(MergeStrategy(kind: TakeAll))
        .withPriority(1)
    if self.config.get("text.completion.document.enable", true):
      self.completionEngine.addProvider newCompletionProviderDocument(self.document)
        .withMergeStrategy(MergeStrategy(kind: FillN, min: 5, max: 20))
        .withPriority(0)

  self.onDocumentChanged.invoke((oldDocument.Document,))
  self.handleDocumentChanged()

proc textEditorDeinit*(self: DocumentEditor) =
  let self = self.TextDocumentEditor
  joinTextChunkJobs(cast[pointer](self))
  self.editors.unregisterEditor(self)
  self.eventBus.emit(&"editor/{self.id}/destroy", $self.id)

  self.platform.onFocusChanged.unsubscribe self.onFocusChangedHandle

  self.configService.removeStore(self.config)

  if self.diffEditor.isNotNil:
    self.closeDiff()

  self.clearDocument()

  for c in self.components:
    componentDeinitialize(c)

  if self.blinkCursorTask.isNotNil: self.blinkCursorTask.pause()
  if self.showSignatureHelpTask.isNotNil: self.showSignatureHelpTask.pause()

  if self.completionEngine.isNotNil:
    self.completionEngine.onCompletionsUpdated.unsubscribe(self.onCompletionsUpdatedHandle)

  {.gcsafe.}:
    let i = allTextEditors.find(self)
    allTextEditors.removeSwap(i)

  self[] = default(typeof(self[]))

proc createEventHandler(self: TextDocumentEditor, config: EventHandlerConfig): EventHandler =
  if self.eventHandlerOverrides.contains(config.context):
    result = self.eventHandlerOverrides[config.context](config)
  else:
    assignEventHandler(result, config):
      onAction:
        if self.handleAction(action, arg, record=true).isSome:
          Handled
        else:
          Ignored
      onInput:
        self.handleInput input, record=true

proc getConfigEventHandlers(self: TextDocumentEditor): seq[EventHandler] =
  let modes = self.config.getTextModes()

  var rebuild = false
  if modes.len != self.mEventHandlers.len:
    rebuild = true
  else:
    for i, mode in modes:
      if self.mEventHandlers[i].config.context != mode:
        rebuild = true
        break

  if rebuild:
    self.mEventHandlers.setLen(modes.len)
    for i, mode in modes:
      let config = self.events.getEventHandlerConfig(mode)
      self.mEventHandlers[i] = self.createEventHandler(config)

  return self.mEventHandlers

proc textEditorGetEventHandlers(self: DocumentEditor, inject: Table[string, EventHandler]): seq[EventHandler] =
  let self = self.TextDocumentEditor
  result = self.getConfigEventHandlers()

  if inject.contains("above-mode"):
    result.add inject["above-mode"]

  if self.snippetComponent.currentSnippetData.isSome:
    let tabStopMode = self.config.getTextTabStopMode()
    if self.tabStopEventHandler == nil or self.tabStopEventHandler.config.context != tabStopMode:
      let config = self.events.getEventHandlerConfig(tabStopMode)
      assignEventHandler(self.tabStopEventHandler, config):
        onAction:
          if self.handleAction(action, arg, record=true).isSome:
            Handled
          else:
            Ignored
        onInput:
          self.handleInput input, record=true

    result.add self.tabStopEventHandler

  if self.hoverComponent.showHover and self.hoverComponent.hoverView != nil:
    result.add self.hoverComponent.hoverView.getEventHandlers(inject)

  elif self.hoverComponent.overlayViews.len > 0:
    result.add self.hoverComponent.overlayViews[^1].getEventHandlers(inject)

  if self.hoverComponent.showHover:
    let hoverMode = self.config.getTextHoverMode()
    if self.hoverEventHandler == nil or self.hoverEventHandler.config.context != hoverMode:
      let config = self.events.getEventHandlerConfig(hoverMode)
      assignEventHandler(self.hoverEventHandler, config):
        onAction:
          if self.handleAction(action, arg, record=true).isSome:
            Handled
          else:
            Ignored
        onInput:
          self.handleInput input, record=true

    if self.hoverEventHandler != nil:
      result.add self.hoverEventHandler

  if self.showCompletions:
    let completionMode = self.config.getTextCompletionMode()
    if self.completionEventHandler == nil or self.completionEventHandler.config.context != completionMode:
      let config = self.events.getEventHandlerConfig(completionMode)
      assignEventHandler(self.completionEventHandler, config):
        onAction:
          if self.handleAction(action, arg, record=true).isSome:
            Handled
          else:
            Ignored
        onInput:
          self.handleInput input, record=true

    result.add self.completionEventHandler

  if inject.contains("above-completion"):
    result.add inject["above-completion"]

proc tabWidth*(self: TextDocumentEditor): int =
  result = self.config.getTextTabWidth()
  if result == 0:
    log lvlError, &"Invalid tab width of 0 for editor '{self.getFileName()}'"
    return 4

proc requiredSignColumnWidth*(self: TextDocumentEditor): int =
  let selection = self.visibleTextRange(2)
  return self.decorations.requiredSignColumnWidth(selection.first.line...selection.last.line)

proc lineNumberBounds*(self: TextDocumentEditor): Vec2 =
  # line numbers
  let lineNumbers = self.config.getUiLineNumbers()
  let maxLineNumber = case lineNumbers
    of LineNumbers.Absolute: self.document.numLines
    of LineNumbers.Relative: 99
    else: 0
  let maxLineNumberLen = ($maxLineNumber).len + 1

  let lineNumberPadding = self.platform.charWidth
  result = if lineNumbers != LineNumbers.None:
    vec2(maxLineNumberLen.float32 * self.platform.charWidth + lineNumberPadding, self.platform.totalLineHeight)
  else:
    vec2()

  result.x += self.requiredSignColumnWidth().float * self.platform.charWidth

proc lineNumberWidth*(self: TextDocumentEditor): float =
  return self.lineNumberBounds.x.ceil

proc preRender*(self: TextDocumentEditor, bounds: Rect) =
  if self.document.isNil or not self.document.isInitialized:
    return

  if self.document.requiresLoad:
    self.document.load()

  self.textEditorComponent.lineNumberBounds = self.lineNumberBounds()

  let charWidth = if self.wrapCharWidth > 0: self.wrapCharWidth.float else: self.platform.charWidth
  # todo: this should account for the line number width
  let wrapWidth = if self.diffMain.config.getTextWrapLines():
    let wrapMargin = self.config.getTextWrapMargin()
    let lineNumberWidth = self.lineNumberWidth()
    max(floor((bounds.w - lineNumberWidth) / charWidth).int - wrapMargin, 10)
  else:
    0

  self.displayMap.setTabWidth(self.tabWidth())

  if self.displayMap.remoteId != self.document.buffer.remoteId:
    self.displayMap.setBuffer(self.document.buffer.snapshot.clone())

  if self.document.rope.len > 1:
    self.displayMap.update(wrapWidth)

  if self.configChanged:
    self.configChanged = false
    asyncSpawn self.updateColorOverlays()

  self.document.resolveDiagnosticAnchors()
  self.inlayHints.preRender()

  let newVersion = (self.document.buffer.version, self.selections[^1].last)
  if self.showCompletions and newVersion != self.lastCompletionTrigger:
    if self.completionEngine.isNotNil:
      self.completionEngine.updateCompletions()
    self.lastCompletionTrigger = newVersion

  if self.showCompletions:
    self.updateCompletionsFromEngine()

proc handleDocumentChanged*(self: TextDocumentEditor) =
  self.selection = (self.clampCursor self.selection.first, self.clampCursor self.selection.last)
  self.cursorHistories.setLen(0)
  self.searchComponent.updateSearchResults()
  self.config.detail = self.document.filename

proc textEditorHandleActivate(self: DocumentEditor) =
  let self = self.TextDocumentEditor
  self.startBlinkCursorTask()
  if self.diffEditor.isNotNil and self.diffEditorActive:
    self.diffEditor.active = true

proc textEditorHandleDeactivate(self: DocumentEditor) =
  let self = self.TextDocumentEditor
  log lvlInfo, fmt"Deactivate '{self.document.filename}'"
  if self.diffEditor.isNotNil:
    self.diffEditor.active = false
  if self.blinkCursorTask.isNotNil:
    self.blinkCursorTask.pause()
    self.cursorVisible = true
    self.markDirty()

proc textEditorGetActiveSubEditor(self: DocumentEditor): DocumentEditor {.gcsafe, raises: [].} =
  self.TextDocumentEditor.activeDiffEditor()

proc setDiffEditorActive*(self: TextDocumentEditor, active: bool) =
  ## Makes the diff (old) side or the main side of a diff view receive input.
  let self = self.diffMain
  let active = active and self.diffEditor.isNotNil
  if self.diffEditorActive == active:
    return
  self.diffEditorActive = active
  if self.diffEditor.isNotNil:
    self.diffEditor.active = active and self.active
    self.diffEditor.markDirty()
  self.markDirty()

proc disableScrolling*(self: TextDocumentEditor): bool =
  self.config.getTextDisableScrolling()

proc `disableScrolling=`*(self: TextDocumentEditor, val: bool) =
  self.config.setTextDisableScrolling(val)

proc scrollToCursor*(self: TextDocumentEditor, cursor: Cursor, margin: Option[float] = float.none,
    scrollBehaviour = ScrollBehaviour.none, relativePosition: float = 0.5) =
  if self.disableScrolling:
    return

  # debugf"scrollToCursor {cursor}, {margin}, {scrollBehaviour}"

  let targetPoint = cursor.toPoint

  # debugf"scrollToCursor {cursor}, {margin}, {scrollBehaviour.get(self.defaultScrollBehaviour)}"
  let (centerY, centerOffscreenY) = case scrollBehaviour.get(self.defaultScrollBehaviour):
    of CenterAlways: (true, false)
    of CenterOffscreen: (false, true)
    of CenterMargin: (false, false)
    of ScrollToMargin: (false, false)
    of TopOfScreen: (false, false)

  self.textEditorComponent.requestNuiScrollTo(targetPoint, center = centerY, centerOffscreen = centerOffscreenY)

  self.textEditorComponent.onScroll.invoke()
  self.markDirty()

proc scrollToTop*(self: TextDocumentEditor) =
  self.textEditorComponent.requestNuiScrollToY(point(0, 0), 0)
  self.textEditorComponent.onScroll.invoke()

proc centerCursor*(self: TextDocumentEditor, cursor: Cursor, relativePosition: float = 0.5, snap: bool = false) =
  self.textEditorComponent.requestNuiScrollTo(cursor.toPoint, center = true, centerOffscreen = false, snap = snap)

  self.textEditorComponent.onScroll.invoke()
  self.markDirty()

proc isThickCursor*(self: TextDocumentEditor): bool =
  if not self.platform.supportsThinCursor:
    return true
  return self.config.get(self.getContextWithMode("editor.text.cursor.wide"), false)

proc getCursor(self: TextDocumentEditor, selection: Selection, which: SelectionCursor): Cursor =
  case which
  of Config:
    let key = self.getContextWithMode("editor.text.cursor.movement")
    let configCursor = self.config.get(key, SelectionCursor.Both)
    return self.getCursor(selection, configCursor)
  of Both, Last, LastToFirst:
    return selection.last
  of First:
    return selection.first

proc getCursor(self: TextDocumentEditor, which: SelectionCursor): Cursor =
  return self.getCursor(self.selection, which)

proc moveCursor(self: TextDocumentEditor, cursor: SelectionCursor,
    movement: proc(doc: TextDocumentEditor, c: Cursor, off: int, wrap: bool, includeAfter: bool): Cursor {.gcsafe, raises: [].},
    offset: int, all: bool, wrap: bool = false, includeAfter: bool = false) =
  case cursor
  of Config:
    let key = self.getContextWithMode("editor.text.cursor.movement")
    let configCursor = self.config.get(key, SelectionCursor.Both)
    self.moveCursor(configCursor, movement, offset, all, wrap, includeAfter)

  of Both:
    if all:
      self.selections = self.selections.map (s) =>
        movement(self, s.last, offset, wrap, includeAfter).toSelection
    else:
      var selections = self.selections
      selections[selections.high] = movement(self, selections[selections.high].last, offset,
        wrap, includeAfter).toSelection
      self.selections = selections
    self.scrollToCursor(self.selection.last)

  of First:
    if all:
      self.selections = self.selections.map (s) =>
        (movement(self, s.first, offset, wrap, includeAfter), s.last)
    else:
      var selections = self.selections
      selections[selections.high] = (
        movement(self, selections[selections.high].first, offset, wrap, includeAfter),
        selections[selections.high].last
      )
      self.selections = selections
    self.scrollToCursor(self.selection.first)

  of Last:
    if all:
      self.selections = self.selections.map (s) =>
        (s.first, movement(self, s.last, offset, wrap, includeAfter))
    else:
      var selections = self.selections
      selections[selections.high] = (
        selections[selections.high].first,
        movement(self, selections[selections.high].last, offset, wrap, includeAfter)
      )
      self.selections = selections
    self.scrollToCursor(self.selection.last)

  of LastToFirst:
    if all:
      self.selections = self.selections.map (s) =>
        (s.last, movement(self, s.last, offset, wrap, includeAfter))
    else:
      var selections = self.selections
      selections[selections.high] = (
        selections[selections.high].last,
        movement(self, selections[selections.high].last, offset, wrap, includeAfter)
      )
      self.selections = selections
    self.scrollToCursor(self.selection.last)

proc toJson*(self: api.TextDocumentEditor, opt = initToJsonOptions()): JsonNode =
  result = newJObject()
  result["type"] = newJString("editor.text")
  result["id"] = newJInt(self.id.int64)

proc fromJsonHook*(t: var api.TextDocumentEditor, jsonNode: JsonNode) {.raises: [ValueError].} =
  t.id = jsonNode["id"].jsonTo(api.EditorId)

# proc logOverlayMap(self: TextDocumentEditor) =
#   debug &"\n{self.displayMap.overlay.snapshot}"

proc enableAutoReload*(self: TextDocumentEditor, enabled: bool) =
  self.document.enableAutoReload(enabled)

proc setLanguageAsync(self: TextDocumentEditor) {.async.} =
  var builder = SelectorPopupBuilder()
  builder.scope = "text-languages".some
  builder.scaleX = 0.85
  builder.scaleY = 0.8

  let languages = self.config.get("lang")
  if languages.kind != JObject:
    return

  var res = newSeq[FinderItem]()
  for language in languages.fields.keys:
    res.add FinderItem(
      displayName: language,
    )

  let finder = newFinder(newStaticDataSource(res), filterAndSort=true)
  builder.finder = finder.some

  builder.handleItemConfirmed = proc(popup: ISelectorPopup, item: FinderItem): bool =
    if self.document.isNotNil:
      self.document.languageId = item.displayName
    true

  discard self.layout.pushSelectorPopup(builder)

proc changeLanguage*(self: TextDocumentEditor) =
  asyncSpawn self.setLanguageAsync()

proc setLanguage*(self: TextDocumentEditor, language: string = "") =
  self.document.languageId = language

proc getFileName*(self: TextDocumentEditor): string =
  if self.document.isNil:
    return ""
  return self.document.filename

proc lineCount(self: TextDocumentEditor): int =
  return self.document.numLines

proc lineLength*(self: TextDocumentEditor, line: int): int =
  return self.document.lineLength(line)

proc numDisplayLines*(self: TextDocumentEditor): int =
  return self.displayMap.toDisplayPoint(self.document.rope.summary.lines).row.int + 1

proc displayEndPoint*(self: TextDocumentEditor): DisplayPoint =
  return self.displayMap.toDisplayPoint(self.document.rope.summary.lines)

proc endDisplayPoint*(self: TextDocumentEditor): DisplayPoint =
  return self.displayMap.endDisplayPoint

proc endPoint*(self: TextDocumentEditor): Point =
  return self.displayMap.buffer.visibleText.endPoint

proc numWrapLines*(self: TextDocumentEditor): int =
  return self.displayMap.wrapMap.endWrapPoint.row.int + 1

proc wrapEndPoint*(self: TextDocumentEditor): WrapPoint =
  return self.displayMap.wrapMap.endWrapPoint

proc screenLineCount*(self: TextDocumentEditor): int =
  ## Returns the number of lines that can be shown on the screen
  ## This value depends on the size of the view this editor is in and the font size
  if self.textEditorComponent != nil:
    let visibleLines = self.textEditorComponent.screenLineCount()
    if visibleLines > 0:
      return visibleLines
  # todo
  return (self.lastContentBounds.h / self.platform.totalLineHeight).int

proc visibleDisplayRange*(self: TextDocumentEditor, buffer: int = 0): Range[DisplayPoint] =
  assert self.numDisplayLines > 0
  if self.textEditorComponent != nil:
    return self.textEditorComponent.visibleDisplayRange(buffer)
  return displayPoint(0, 0)...displayPoint(0, 0)

proc visibleTextRange*(self: TextDocumentEditor, buffer: int = 0): Selection =
  if self.textEditorComponent != nil:
    let range = self.textEditorComponent.visibleTextRange(buffer)
    return (range.a.toCursor, range.b.toCursor)
  return ((0, 0), (0, 0))

proc evaluateJsNode(c: var TSTreeCursor, rope: Rope, floatingPoint: var bool): float64 =
  let node = c.currentNode

  template checkRes(b: untyped): untyped =
    if not b:
      return 0

  case node.nodeType
  of "program":
    checkRes c.gotoFirstChild()
    return c.evaluateJsNode(rope, floatingPoint)

  of "expression_statement":
    checkRes c.gotoFirstChild()
    return c.evaluateJsNode(rope, floatingPoint)

  of "binary_expression":
    checkRes c.gotoFirstChild()
    checkRes c.gotoNextSibling()
    let op = c.currentNode.nodeType
    checkRes c.gotoParent()

    checkRes c.gotoFirstChild()
    let a = c.evaluateJsNode(rope, floatingPoint)
    checkRes c.gotoLastChild()
    let b = c.evaluateJsNode(rope, floatingPoint)
    checkRes c.gotoParent()
    return case op
    of "+": a + b
    of "-": a - b
    of "*": a * b
    of "/":
      let res = a / b
      if res != res.int.float:
        floatingPoint = true
      res
    of "%": a mod b
    else: a

  of "unary_expression":
    checkRes c.gotoFirstChild()
    let op = c.currentNode.nodeType
    checkRes c.gotoNextSibling()
    let a = c.evaluateJsNode(rope, floatingPoint)
    checkRes c.gotoParent()
    return case op
    of "+": a
    of "-": -a
    else: a

  of "parenthesized_expression":
    checkRes c.gotoFirstChild()
    checkRes c.gotoNextSibling()
    let a = c.evaluateJsNode(rope, floatingPoint)
    checkRes c.gotoParent()
    return a

  of "number":
    let valStr = $rope.slice(node.getRange.toSelection.toRange)
    if valStr.contains("."):
      floatingPoint = true
    let val = valStr.parseFloat.catch(0)
    checkRes c.gotoParent()
    return val

  else:
    log lvlWarn, &"Unknown js tree node type '{node.nodeType}': {node}"
    return 0

proc evaluateExpressionAsync(self: TextDocumentEditor, selections: Selections, inclusiveEnd: bool = false, prefix: string = "", suffix: string = "", addSelectionIndex: bool = false) {.async.} =
  let l = self.vfs.getTreesitterLanguage("javascript").await
  if l.getSome(l):
    withParser(p):
      if not p.setLanguage(l):
        log lvlError, &"Failed to parse: couldn't set parser language"
        return

      var texts: seq[string]
      for i, selection in selections:
        let originalText = self.document.contentString(selection, inclusiveEnd)
        var text = prefix & originalText & suffix
        if addSelectionIndex:
          text.add "+"
          text.add $i

        let rope = Rope.new(text)
        let tree = p.parseString(text)
        if tree.isNotNil:
          defer:
            tree.delete()
          tree.root.withTreeCursor(c):
            var floatingPoint = false
            let res = c.evaluateJsNode(rope, floatingPoint)
            let resStr = if floatingPoint:
              $res
            else:
              $int(res.round)
            texts.add resStr
        else:
          texts.add originalText

      assert selections.len == texts.len
      let selections = self.document.edit(selections, self.selections, texts, inclusiveEnd=inclusiveEnd)
      if inclusiveEnd:
        self.selections = selections.mapIt((it.first, self.doMoveCursorColumn(it.last, -1)))
      else:
        self.selections = selections

proc evaluateExpressions*(self: TextDocumentEditor, selections: Selections, inclusiveEnd: bool = false, prefix: string = "", suffix: string = "", addSelectionIndex: bool = false) =
  asyncSpawn self.evaluateExpressionAsync(selections, inclusiveEnd, prefix, suffix, addSelectionIndex)

# todo: remove
proc doMoveCursorLine(self: TextDocumentEditor, cursor: Cursor, offset: int, wrap: bool = false, includeAfter: bool = false): Cursor =
  var cursor = cursor
  let line = cursor.line + offset
  if line < 0:
    cursor = (0, cursor.column)
  elif line >= self.document.numLines:
    cursor = (self.document.numLines - 1, cursor.column)
  else:
    cursor.line = line
    let wrapPoint = self.displayMap.toWrapPoint(Point.init(line, 0))
    cursor.column = self.displayMap.toPoint(wrapPoint(wrapPoint.row.int, self.textEditorComponent.targetColumn)).column.int
  return self.clampCursor(cursor, includeAfter)

proc setDefaultScrollBehaviour*(self: TextDocumentEditor, scrollBehaviour: ScrollBehaviour) =
  self.defaultScrollBehaviour = scrollBehaviour

# todo: remove
proc doMoveCursorVisualLine(self: TextDocumentEditor, cursor: Cursor, offset: int, wrap: bool = false, includeAfter: bool = false, targetColumn: Option[int] = int.none): Cursor =
  let targetColumn = targetColumn.get(self.textEditorComponent.targetColumn)
  let wrapPointOld = self.displayMap.toWrapPoint(cursor.toPoint)
  let wrapPoint = wrapPoint(max(wrapPointOld.row.int + offset, 0), targetColumn).clamp(wrapPoint()...self.wrapEndPoint)
  let newCursor = self.displayMap.toPoint(wrapPoint, if offset < 0: Bias.Left else: Bias.Right).toCursor
  # debugf"visline: {cursor.toPoint} -> {wrapPointOld} -> {wrapPoint} -> {newCursor}"
  if offset < 0 and newCursor.line > 0 and newCursor.line == cursor.line and self.displayMap.toWrapPoint(newCursor.toPoint).row == wrapPointOld.row:
    let newCursor2 = point(cursor.line - 1, self.document.rope.lineLen(cursor.line - 1))
    let displayPoint = self.displayMap.toDisplayPoint(newCursor2)
    let displayPoint2 = displayPoint(displayPoint.row, targetColumn.uint32)
    let point = self.displayMap.toPoint(displayPoint2)

    # echo &"doMoveCursorVisualLine {cursor}, {offset} -> {newCursor2} -> {displayPoint} -> {displayPoint2} -> {point}"
    return point.toCursor
  elif offset > 0:
    # go to wrap point and back to point one more time because if we land inside of e.g an overlay then the position will
    # be clamped which can screw up the target column we set before, so we need to calculate the target column again.
    let wrapPoint2 = wrapPoint(self.displayMap.toWrapPoint(newCursor.toPoint).row, targetColumn).clamp(wrapPoint()...self.wrapEndPoint)
    let newCursor2 = self.displayMap.toPoint(wrapPoint2, if offset < 0: Bias.Left else: Bias.Right).toCursor

    # echo &"doMoveCursorVisualLine {cursor}, {offset} -> {newCursor}, wp: {wrapPointOld} -> {wrapPoint} -> {self.displayMap.toWrapPoint(newCursor.toPoint)}, {wrapPoint2} -> {newCursor2}"
    if newCursor2.line >= self.document.numLines:
      return cursor
    return self.clampCursor(newCursor2, includeAfter)

  if newCursor.line >= self.document.numLines:
    return cursor
  return self.clampCursor(newCursor, includeAfter)

# todo: remove
proc doMoveCursorLineCenter(self: TextDocumentEditor, cursor: Cursor, offset: int, wrap: bool, includeAfter: bool): Cursor =
  return (cursor.line, self.document.lineLength(cursor.line) div 2)

# todo: remove
proc doMoveCursorCenter(self: TextDocumentEditor, cursor: Cursor, offset: int, wrap: bool, includeAfter: bool): Cursor =
  let r = self.visibleDisplayRange()
  let line = clamp((r.a.row.int + r.b.row.int) div 2, 0, self.numDisplayLines - 1)
  return self.displayMap.toPoint(displayPoint(line, self.textEditorComponent.targetColumn)).toCursor

# todo: remove
proc doMoveCursorColumn(self: TextDocumentEditor, cursor: Cursor, offset: int, wrap: bool = true, includeAfter: bool = true): Cursor =
  var cursor = cursor

  if cursor.line notin 0..<self.document.numLines:
    return cursor

  var c = self.document.rope.cursorT(cursor.toPoint)
  var lastIndex = self.document.rope.lastValidIndex(cursor.line, includeAfter)

  if offset > 0:
    for i in 0..<offset:
      if cursor.column >= lastIndex:
        if not wrap:
          break
        if cursor.line < self.document.numLines - 1:
          cursor.line = cursor.line + 1
          cursor.column = 0
          lastIndex = self.document.rope.lastValidIndex(cursor.line, includeAfter)
          c.seekForward(point(cursor.line, 0))
          continue
        else:
          cursor.column = lastIndex
          break

      c.seekNextRune()
      cursor = c.position.toCursor

  elif offset < 0:
    for i in 0..<(-offset):
      if cursor.column == 0:
        if not wrap:
          break
        if cursor.line > 0:
          cursor.line = cursor.line - 1
          lastIndex = self.document.rope.lastValidIndex(cursor.line, includeAfter)
          c.seekPrevRune()
          if not includeAfter:
            c.seekPrevRune()
          cursor.column = lastIndex
          continue
        else:
          cursor.column = 0
          break

      c.seekPrevRune()
      cursor = c.position.toCursor

  return self.clampCursor(cursor, includeAfter)

proc includeSelectionEnd*(self: TextDocumentEditor, res: Selection, includeAfter: bool = true): Selection =
    result = res
    if not includeAfter:
      result = (res.first, self.doMoveCursorColumn(res.last, -1, wrap = false))

proc toggleFlag*(self: TextDocumentEditor, key: string) =
  try:
    let value = self.config.get(key, false)
    self.config.set(key, not value)
  except CatchableError:
    discard

proc setConfig*(self: TextDocumentEditor, key: string, value: JsonNode) =
  self.config.set(key, value)

proc getConfig*(self: TextDocumentEditor, key: string): JsonNode =
  self.config.get(key, newJexNull()).toJson()

proc removeMode*(self: TextDocumentEditor, mode: string) =
  self.cursorVisible = true
  if self.blinkCursorTask.isNotNil and self.active:
    self.blinkCursorTask.reschedule()

  var modes = self.config.getTextModes()
  let i = modes.find(mode)
  if i == -1:
    return

  modes.removeShift(mode)
  self.config.setTextModes(modes)

  let handler = self.config.getTextModeChangedHandlerCommand()
  if handler != "":
    discard self.handleAction(handler, &"{self.id} {[mode].toJson} []", record = false)

  self.markDirty()

proc setMode*(self: TextDocumentEditor, mode: string, exclusive: bool = true, forceNotify: bool = false) =
  ## Sets the current mode of the editor.
  ## If `mode` is "", then no additional scope will be pushed on the scope stac.k
  ## If mode is e.g. "insert",
  ## then the scope "editor.text.insert" will be pushed on the scope stack above "editor.text"
  ## Don't use "completion", as that is used for when a completion window is open.
  if mode == "completion":
    log(lvlError, fmt"Can't set mode to '{mode}'")
    return

  self.cursorVisible = true
  if self.blinkCursorTask.isNotNil and self.active:
    self.blinkCursorTask.reschedule()

  let prefix = if exclusive:
    let i = mode.find('.')
    if i != -1:
      mode[0..i]
    else:
      ""
  else:
    ""

  var changed = false
  var removedModes = newSeq[string]()
  var modes = self.config.getTextModes()
  let alreadyContained = modes.find(mode) != -1
  var i = 0
  if exclusive and prefix != "":
    while i < modes.len:
      if modes[i].startsWith(prefix) and modes[i] != mode:
        removedModes.add(modes[i])
        modes.removeShift(i)
        changed = true
        continue
      inc i

  if not alreadyContained and mode != "":
    modes.add(mode)
    changed = true

  if not changed and not forceNotify:
    return

  self.config.setTextModes(modes)

  self.onModeChanged.invoke (removedModes, @[mode])
  let handler = self.config.getTextModeChangedHandlerCommand()
  if handler != "":
    discard self.handleAction(handler, &"{self.id} {removedModes.toJson} {[mode].toJson}", record = false)

  self.markDirty()

proc setDefaultMode*(self: TextDocumentEditor, forceNotify: bool = false) =
  self.setMode(self.config.getTextDefaultMode(), forceNotify = forceNotify)

proc mode*(self: TextDocumentEditor): string =
  ## Returns the current mode of the text editor, or "" if there is no mode
  let modes = self.config.getTextModes()
  if modes.len > 0:
    return modes.last
  return ""

proc modes*(self: TextDocumentEditor): seq[string] =
  ## Returns the current modes of the text editor
  return self.config.getTextModes()

proc getContextWithMode(self: TextDocumentEditor, context: string): string =
  ## Appends the current mode to context
  return context & "." & $self.mode

proc updateTargetColumn*(self: TextDocumentEditor, cursor: SelectionCursor = Last) =
  let cursor = self.getCursor(cursor)
  self.textEditorComponent.updateTargetColumn(cursor.toPoint)

proc getRevision*(self: TextDocumentEditor): int =
  return self.document.revision

proc getUsage*(self: TextDocumentEditor): string =
  return self.usage

proc getChar*(self: TextDocumentEditor, cursor: Cursor): char =
  return self.document.rope.slice(Point).charAt(cursor.toPoint)

proc getText*(self: TextDocumentEditor, selection: Selection, inclusiveEnd: bool = false): string =
  return self.document.contentString(selection, inclusiveEnd)

proc getLine*(self: TextDocumentEditor, line: int): string =
  return $self.document.getLine(line)

proc insert*(self: TextDocumentEditor, selections: seq[Selection], text: string, notify: bool = true, record: bool = true): seq[Selection] =
  return self.document.edit(selections, self.selections, [text], notify, record)

proc delete*(self: TextDocumentEditor, selections: seq[Selection], notify: bool = true, record: bool = true, inclusiveEnd: bool = false): seq[Selection] =
  return self.document.edit(selections, self.selections, [""], notify, record, inclusiveEnd=inclusiveEnd)

proc edit*(self: TextDocumentEditor, selections: seq[Selection], texts: seq[string],
    notify: bool = true, record: bool = true, inclusiveEnd: bool = false): seq[Selection] =
  if self.document.readOnly:
    return @selections
  return self.document.edit(selections, self.selections, texts, notify, record, inclusiveEnd=inclusiveEnd)

proc getContent*(self: TextDocumentEditor): string =
  $self.document.contentString

proc getCursors*(self: TextDocumentEditor): string =
  $self.selections

proc selectPrev*(self: TextDocumentEditor) =
  self.textEditorComponent.selectPrev()

proc selectNext*(self: TextDocumentEditor) =
  self.textEditorComponent.selectNext()

proc getParentNodeSelection(self: TextDocumentEditor, selection: Selection, includeAfter: bool = true): Selection =
  if self.document.tsTree.isNil:
    return selection

  let tree = self.document.tsTree

  var node = tree.root.descendantForRange(selection.tsRange)
  while node != tree.root:
    var r = self.includeSelectionEnd(node.getRange.toSelection, includeAfter)
    if r != selection:
      break

    node = node.parent

  result = node.getRange.toSelection
  result = self.includeSelectionEnd(result, includeAfter)

proc getParentNodeSelections(self: TextDocumentEditor, selections: Selections, includeAfter: bool = true): Selections =
  return selections.mapIt(self.getParentNodeSelection(it, includeAfter))

proc printTreesitterMemoryUsage*(self: TextDocumentEditor) =
  let allocated = treesitter.tsAllocated
  let freed = treesitter.tsFreed
  log lvlInfo, &"Treesitter allocated: {allocated.float / 1000000.0} MB, freed: {freed.float / 1000000.0} MB, total: {(allocated - freed).float / 1000000.0} MB"

proc printTreesitterTree*(self: TextDocumentEditor) =
  if self.document.tsTree.isNil:
    log lvlError, "No tree available."
    return

  for layer in self.document.treesitterComponent.syntaxMap.snapshot.layers:
    let tree = layer.tree

    log lvlInfo, $tree.root

proc printTreesitterTreeUnderCursor*(self: TextDocumentEditor) =
  if self.document.tsTree.isNil:
    log lvlError, "No tree available."
    return

  let selectionRange = self.selection.normalized.tsRange
  let byteIndex = self.document.rope.toOffset(selectionRange.last.toPoint)
  var message = ""
  for tree in self.document.treesitterComponent.syntaxMap.snapshot.treesOverlapping(byteIndex...byteIndex):
    let node = tree.root.descendantForRange(selectionRange)
    message.add $node
    message.add "\n"

  if self.services.getService(ToastService).getSome(toasts):
    toasts.showToast("Treesitter tree", message, "info")
  log lvlInfo, message

# todo
proc selectParentCurrentTs*(self: TextDocumentEditor, includeAfter: bool = true) =
  self.`selections=`(self.getParentNodeSelections(self.selections, includeAfter), addToHistory = true.some)

proc getNextNodeWithSameType*(self: TextDocumentEditor, selection: Selection, offset: int = 0,
    includeAfter: bool = true, wrap: bool = true, stepIn: bool = true, stepOut: bool = true): Option[Selection] =

  if self.document.tsTree.isNil:
    return Selection.none

  let selectionRange = selection.tsRange
  let originalNode = self.document.tsTree.root.descendantForRange(selectionRange)
  let targetType = originalNode.nodeType

  var targetNode = TSNode.none
  originalNode.withTreeCursor(cursor):
    var indentLevel = cursor.currentDepth
    var down = true
    var node = originalNode

    while true:
      if cursor.currentNode != originalNode and cursor.currentNode.nodeType == targetType:
        targetNode = cursor.currentNode.some
        break

      if down and stepIn and cursor.gotoFirstChild():
        indentLevel += 1
        continue

      if cursor.gotoNextSibling():
        down = true
        continue

      if (cursor.currentNode != node or stepOut) and cursor.gotoParent():
        indentLevel -= 1
        down = false
        continue

      if cursor.currentNode == node:
        let prevNode = node
        node = node.parent
        if node.isNull:
          break

        cursor.reset(node)

        assert cursor.gotoFirstChild()
        while cursor.currentNode != prevNode:
          assert cursor.gotoNextSibling()

        down = false
        continue

      break

  if targetNode.getSome(targetNode):
    var res = targetNode.getRange.toSelection
    res = self.includeSelectionEnd(res, includeAfter)
    return res.some

  return Selection.none

proc shouldShowCompletionsAt*(self: TextDocumentEditor, cursor: Cursor): bool =
  ## Returns true if the completion window should automatically open at the given position
  # todo: use RopeCursor
  if cursor.column <= 0 or cursor.column > self.document.rope.lineLen(cursor.line):
    return false

  var c = self.document.rope.cursorT(cursor.toPoint)
  c.seekPrevRune()
  let previousRune = c.currentRune()
  let wordRunes = self.document.config.getTextCompletionWordChars()
  let extraTriggerChars = if self.document.completionTriggerCharacters.len > 0:
    self.document.completionTriggerCharacters
  else:
    {'.'}

  if previousRune in wordRunes or (previousRune.int <= char.high.int and previousRune.char in extraTriggerChars):
    return true

  return false

proc autoShowSignatureHelp*(self: TextDocumentEditor, insertedText: string) =
  if self.showSignatureHelp:
    return

  let triggerChars = self.config.getTextSignatureHelpTriggerChars()
  if insertedText.len > 0 and $insertedText[0] in triggerChars:
    self.showSignatureHelp()

  elif self.config.getTextSignatureHelpTriggerOnEditInArgs():
    let move = self.config.getTextSignatureHelpMove()
    let argListRanges = self.getSelectionsForMove(@[self.selection], move)
    if argListRanges.len > 0:
      self.showSignatureHelp()

proc disableCompletions*(self: TextDocumentEditor): bool =
  self.config.getTextDisableCompletions()

proc autoShowCompletions*(self: TextDocumentEditor) =
  if self.disableCompletions:
    return
  if self.shouldShowCompletionsAt(self.selection.last):
    self.showCompletionWindow()
  else:
    self.hideCompletions()

proc insertText*(self: TextDocumentEditor, text: string, autoIndent: bool = true, autoClose: Option[bool] = bool.none) =
  if self.document.readOnly:
    return
  if self.document.singleLine and text == "\n":
    return

  let originalSelections = self.selections.normalized
  var selections = originalSelections
  var resultSelectionsRelative = newSeq[Cursor]()
  for i in 0..<selections.len:
    resultSelectionsRelative.add TextSummary.init(text).lines.toCursor

  var texts = @[text]

  # Check if we insert a character which corresponds to an automatically opened (, [, { or <
  var insertedExistingAutoClose = false
  if text.len > 0 and text == self.lastAutoCloseText:
    var lastAutoCloseLocations = initHashSet[Cursor]()
    for anchor in self.lastAutoCloseLocations:
      let cursor = anchor.summaryOpt(Point, self.document.buffer.snapshot)
      if cursor.isSome:
        lastAutoCloseLocations.incl cursor.get.toCursor

    # Modify selections to move the last cursor right by one if inserting an auto closing character
    if self.lastAutoCloseLocations.len > 0:
      for s in selections.mitems:
        if s.isEmpty and s.last in lastAutoCloseLocations and self.document.runeAt(s.last) == text.runeAt(0):
          s.last.column += 1
          insertedExistingAutoClose = true

  var allWhitespace = false # True if all lines where we insert start with whitespace
  var insertedAutoIndent = false
  if text == "\n":
    allWhitespace = true
    for selection in selections:
      if selection.first != selection.last:
        allWhitespace = false
        break
      for c in self.document.getLine(selection.first.line).chars:
        if c != ' ' and c != '\t':
          allWhitespace = false
          break
      if not allWhitespace:
        break

    if allWhitespace:
      for s in selections.mitems:
        s.first.column = 0
        s.last = s.first

    elif autoIndent:
      insertedAutoIndent = true
      texts.setLen(selections.len)
      for i in 1..texts.high:
        texts[i] = text

      for i, selection in selections:
        var indentClosing = false
        if selection.first.column > 0:
          let runeLeft = self.document.runeAt (selection.first.line, selection.first.column - 1)
          let runeRight = self.document.runeAt selection.last

          if runeLeft.getMatchingGroupChar() == runeRight:
            indentClosing = true

        # todo: don't use getLine
        let line = $self.document.getLine(selection.last.line)
        let indentStyle = self.document.getIndentStyle()
        let indentWidth = self.document.config.getTextTabWidth()
        let indent = indentForNewLine(self.document.config.getTextIndentAfter(), line, indentStyle, indentWidth, selection.last.column)
        if indent.len > 0:
          texts[i].add indent
          resultSelectionsRelative[i].column += indent.len

          if indentClosing:
            var indentLevel = indentLevelForLine(line, indentWidth)
            texts[i].add "\n"
            texts[i].add getIndentString(indentStyle, indentWidth).repeat(indentLevel)

  elif autoIndent and (text == "}" or text == ")" or text == "]"):
    # Adjust indent of closing paren by searching for the matching opening paren
    let (open, close) = case text[0]
      of ')': ('(', ')')
      of '}': ('{', '}')
      of ']': ('[', ']')
      else:
        assert false
        return

    texts.setLen(0)
    for s in selections.mitems:
      let openLocation = self.document.rope.findSurroundStart((s.first.line, s.first.column - 1), open, close, 1).getOr:
        texts.add text
        continue

      if openLocation.line == s.first.line:
        # Closing paren is on same line as opening paren, don't apply auto indent
        texts.add text
        continue

      # todo: don't use getLine
      let closeIndent = self.document.getLine(s.first.line).firstNonWhitespace
      if closeIndent != s.first.column:
        # Closing paren is not at beginning of line, don't apply auto indent
        texts.add text
        continue

      # todo: don't use getLine
      let openIndent = self.document.getLine(openLocation.line).firstNonWhitespace
      if openIndent == closeIndent:
        # Indent is already correct, just insert the paren
        texts.add text
        continue

      # Copy indent of opening parens line
      # todo: don't use getLine
      let indent = $self.document.getLine(openLocation.line).slice(0...openIndent)
      texts.add indent & text
      s.first.column = 0

  var insertedAutoClose = false
  if not insertedExistingAutoClose and autoClose.get(self.config.getTextAutoInsertClose()):
    case text
    of "(", "{", "[", "\"", "'", "<":
      let close = case text
      of "(": ")"
      of "{": "}"
      of "[": "]"
      of "\"": "\""
      of "'": "'"
      of "<": ">"
      else:
        "?"

      var isAtExpressionStart = false
      for s in selections:
        if self.document.isAtExpressionStart(s.last):
          isAtExpressionStart = true
          break

      var isAfterSpace = false
      if text == "<":
        for s in selections:
          if s.last.column > 0 and self.document.runeAt((s.last.line, s.last.column - 1)) == ' '.Rune:
            isAfterSpace = true
            break

      if not isAtExpressionStart and not isAfterSpace:
        for t in texts.mitems:
          t.add close
        insertedAutoClose = true
        self.lastAutoCloseText = close
    else:
      discard

  var newSelections = self.document.edit(selections, selections, texts)
  selections = newSelections.mapIt(it.last.toSelection)

  for i in 0..newSelections.high:
    if i < resultSelectionsRelative.len:
      selections[i].last = (newSelections[i].first.toPoint + resultSelectionsRelative[i].toPoint).toCursor
      selections[i].first = selections[i].last

  if insertedAutoClose:
    self.lastAutoCloseLocations.setLen(0)
    for s in newSelections.items:
      self.lastAutoCloseLocations.add self.document.buffer.snapshot.anchorAfter(point(s.last.line, s.last.column - 1))

  if allWhitespace:
    for i in 0..min(self.selections.high, originalSelections.high):
      selections[i].first.column = originalSelections[i].first.column
      selections[i].last.column = originalSelections[i].last.column

  self.selections = selections

  self.updateTargetColumn(Last)

  self.autoShowCompletions()
  self.autoShowSignatureHelp(text)

proc insertRawAsync(self: TextDocumentEditor) {.async.} =
  let text = await self.layout.promptString("Enter number")
  if text.isNone or self.document.isNil:
    return

  try:
    var num = 0
    if text.get.startsWith("0x"):
      discard text.get.toOpenArray(2, text.get.high).parseHex(num)
    elif text.get.startsWith("0b"):
      discard text.get.toOpenArray(2, text.get.high).parseBin(num)
    elif text.get.startsWith("0o"):
      discard text.get.toOpenArray(2, text.get.high).parseOct(num)
    else:
      discard text.get.parseInt(num)

    let r = num.Rune
    self.insertText($r)
  except CatchableError as e:
    log lvlError, &"Failed to parse '{text}': {e.msg}"

proc insertRaw*(self: TextDocumentEditor) =
  asyncSpawn self.insertRawAsync()

proc indent*(self: TextDocumentEditor) =
  var linesToIndent = initHashSet[int]()
  for selection in self.selections:
    let selection = selection.normalized
    for l in selection.first.line..selection.last.line:
      if selection.first.line != selection.last.line:
        if l == selection.first.line and selection.first.column == self.document.lineLength(l):
          continue
        if l == selection.last.line and selection.last.column == 0:
          continue
      linesToIndent.incl l

  let indent = self.document.getIndentString()
  var indentSelections: Selections = @[]
  for l in linesToIndent:
    indentSelections.add (l, 0).toSelection

  discard self.document.edit(indentSelections.normalized, self.selections, [indent])

  var selections = self.selections
  for s in selections.mitems:
    if s.first.line in linesToIndent:
      s.first.column += self.document.getIndentColumns()
    if s.last.line in linesToIndent:
      s.last.column += self.document.getIndentColumns()
  self.selections = selections

proc unindent*(self: TextDocumentEditor) =
  var linesToIndent = initHashSet[int]()
  for selection in self.selections:
    let selection = selection.normalized
    for l in selection.first.line..selection.last.line:
      if selection.first.line != selection.last.line:
        if l == selection.first.line and selection.first.column == self.document.lineLength(l):
          continue
        if l == selection.last.line and selection.last.column == 0:
          continue
      linesToIndent.incl l

  var indentSelections: Selections = @[]
  for l in linesToIndent:
    case self.document.getIndentStyle()
    of Spaces:
      let firstNonWhitespace = self.document.rope.indentBytes(l)
      indentSelections.add ((l, 0), (l, min(self.document.getIndentColumns(), firstNonWhitespace)))
    of Tabs:
      indentSelections.add ((l, 0), (l, 1))

  var selections = self.selections
  discard self.document.edit(indentSelections.normalized, self.selections, [""])

  for s in selections.mitems:
    if s.first.line in linesToIndent:
      s.first.column = max(0, s.first.column - self.document.getIndentColumns())
    if s.last.line in linesToIndent:
      s.last.column = max(0, s.last.column - self.document.getIndentColumns())
  self.selections = selections

proc insertIndent*(self: TextDocumentEditor) =
  var insertTexts = newSeq[string]()

  # todo: for spaces, calculate alignment
  let indent = self.document.getIndentString()
  for selection in self.selections:
    insertTexts.add indent

  self.selections = self.document.edit(self.selections, self.selections, insertTexts).mapIt(
    it.last.toSelection)

proc startTransaction*(self: TextDocumentEditor) =
  self.document.startTransaction()

proc endTransaction*(self: TextDocumentEditor) =
  self.document.endTransaction()

proc undo*(self: TextDocumentEditor, checkpoint: string = "word") =
  if self.document.undo(self.selections, true, checkpoint).getSome(selections):
    self.selections = selections
    self.scrollToCursor(Last)

proc redo*(self: TextDocumentEditor, checkpoint: string = "word") =
  if self.document.redo(self.selections, true, checkpoint).getSome(selections):
    self.selections = selections
    self.scrollToCursor(Last)

proc undoToPreviousSibling*(self: TextDocumentEditor, redoUntilBranch: bool = false) =
  if self.document.undoToPreviousSibling(redoUntilBranch).getSome(selections):
    self.selections = selections
    self.scrollToCursor(Last)

proc undoToNextSibling*(self: TextDocumentEditor, redoUntilBranch: bool = false) =
  if self.document.undoToNextSibling(redoUntilBranch).getSome(selections):
    self.selections = selections
    self.scrollToCursor(Last)

proc switchUndoBranch*(self: TextDocumentEditor, targetNode: int32) =
  if self.document.switchUndoBranch(targetNode).getSome(selections):
    self.selections = selections
    self.scrollToCursor(Last)

proc addNextCheckpoint*(self: TextDocumentEditor, checkpoint: string) =
  self.document.addNextCheckpoint checkpoint

proc copyAsync*(self: TextDocumentEditor, register: string, inclusiveEnd: bool): Future[void] {.async.} =
  # log lvlInfo, fmt"copy register into '{register}', inclusiveEnd: {inclusiveEnd}"
  var text = Rope.new()
  var c = self.document.rope.cursorT(Point)

  for i, selection in self.selections:
    let selection = selection.normalized

    if i > 0:
      text.add "\n"

    if c.position.toCursor > selection.first:
      c.resetCursor()
    c.seekForward(selection.first.toPoint)

    var target = selection.last
    if inclusiveEnd and target.column < self.document.lineLength(target.line):
      target.column += 1

    text.add(c.sliceRope(target.toPoint, Bias.Right))

  self.registers.setRegisterAsync(register, Register(kind: Rope, rope: text.move)).await

proc copy*(self: TextDocumentEditor, register: string = "", inclusiveEnd: bool = false) =
  asyncSpawn self.copyAsync(register, inclusiveEnd)

proc pasteAsync*(self: TextDocumentEditor, selections: seq[Selection], registerName: string, inclusiveEnd: bool = false):
    Future[void] {.async.} =
  # log lvlInfo, fmt"paste register from '{registerName}', inclusiveEnd: {inclusiveEnd}"

  var register: Register
  if not self.registers.getRegisterAsync(registerName, register.addr).await:
    return

  if self.document.isNil:
    return

  let numLines = register.numLines()

  let newSelections = if numLines == selections.len and numLines > 1:
    case register.kind
    of RegisterKind.Text:
      let lines = register.text.splitLines()
      self.document.edit(selections, selections, lines, notify=true, record=true, inclusiveEnd=inclusiveEnd)
    of RegisterKind.Rope:
      let lines = register.rope.splitLines()
      self.document.edit(selections, selections, lines, notify=true, record=true, inclusiveEnd=inclusiveEnd)
  else:
    case register.kind
    of RegisterKind.Text:
      self.document.edit(selections, selections, [register.text.move], notify=true, record=true, inclusiveEnd=inclusiveEnd)
    of RegisterKind.Rope:
      self.document.edit(selections, selections, [register.rope.move], notify=true, record=true, inclusiveEnd=inclusiveEnd)

  self.document.endTransaction()

  self.`selections=`(newSelections, addToHistory = true.some)
  self.`selections=`(newSelections.mapIt(it.last.toSelection), addToHistory = true.some)
  # self.selections = newSelections.mapIt(it.last.toSelection)
  self.scrollToCursor(Last)
  self.markDirty()

proc paste*(self: TextDocumentEditor, registerName: string = "", inclusiveEnd: bool = false) =
  asyncSpawn self.pasteAsync(self.selections, registerName, inclusiveEnd)

proc pasteAt*(self: TextDocumentEditor, selections: seq[Selection], registerName: string = "", inclusiveEnd: bool = false) =
  asyncSpawn self.pasteAsync(selections, registerName, inclusiveEnd)

proc scrollText*(self: TextDocumentEditor, amount: float32) =
  if self.disableScrolling:
    return
  self.textEditorComponent.addNuiScrollDeltaY(amount.float)
  self.textEditorComponent.onScroll.invoke()
  self.markDirty()

proc scrollTextHorizontal*(self: TextDocumentEditor, amount: float32) =
  if self.disableScrolling:
    return
  # NUI virtual lists currently provide vertical scrolling only; wire horizontal
  # input when the text renderer supports a content offset.
  self.textEditorComponent.onScroll.invoke()
  self.markDirty()

proc scrollLines*(self: TextDocumentEditor, amount: int) =
  ## Scroll the text up (positive) or down (negative) by the given number of lines

  if self.disableScrolling:
    return

  self.textEditorComponent.addNuiScrollDeltaY(self.platform.totalLineHeight * amount.float)
  self.textEditorComponent.onScroll.invoke()

  self.markDirty()

# todo
proc addCursorBelow*(self: TextDocumentEditor) =
  let newCursor = self.doMoveCursorLine(self.selections[self.selections.high].last, 1).toSelection
  if not self.selections.contains(newCursor):
    self.selections = self.selections & @[newCursor]

# todo
proc addCursorAbove*(self: TextDocumentEditor) =
  let newCursor = self.doMoveCursorLine(self.selections[self.selections.high].last, -1).toSelection
  if not self.selections.contains(newCursor):
    self.selections = self.selections & @[newCursor]

proc getPrevFindResult*(self: TextDocumentEditor, cursor: Cursor, offset: int = 0, includeAfter: bool = true, wrap: bool = true): Selection =
  return self.searchComponent.getPrevFindResult(cursor.toPoint, offset, includeAfter, wrap).toSelection

proc getNextFindResult*(self: TextDocumentEditor, cursor: Cursor, offset: int = 0, includeAfter: bool = true, wrap: bool = true): Selection =
  return self.searchComponent.getNextFindResult(cursor.toPoint, offset, includeAfter, wrap).toSelection

proc createAnchors*(self: TextDocumentEditor, selections: Selections): seq[(Anchor, Anchor)] =
  if self.document.requiresLoad:
    return @[]
  let snapshot {.cursor.} = self.document.buffer.snapshot
  return selections.mapIt (snapshot.anchorAfter(it.first.toPoint), snapshot.anchorBefore(it.last.toPoint))

proc resolveAnchors*(self: TextDocumentEditor, anchors: seq[(Anchor, Anchor)]): Selections =
  if self.document.requiresLoad:
    return @[]
  return anchors.mapIt (it[0].summaryOpt(Point, self.snapshot).get(Point()), it[1].summaryOpt(Point, self.snapshot).get(Point())).toSelection

proc getPrevDiagnostic*(self: TextDocumentEditor, cursor: Cursor, severity: int = 0, offset: int = 0, includeAfter: bool = true, wrap: bool = true): Selection =

  self.document.resolveDiagnosticAnchors()

  var i = 0
  for line in countdown(cursor.line, 0):
    for diagnosticsData in self.document.diagnosticsPerLS.mitems:
      diagnosticsData.diagnosticsPerLine.withValue(line, val):
        let diagnosticsOnCurrentLine {.cursor.} = val[]
        for k in countdown(diagnosticsOnCurrentLine.high, 0):
          let diagnosticIndex = diagnosticsOnCurrentLine[k]
          if diagnosticIndex > diagnosticsData.currentDiagnostics.high:
            continue

          let diagnostic {.cursor.} = diagnosticsData.currentDiagnostics[diagnosticIndex]
          if diagnostic.removed:
            continue

          if severity != 0 and diagnostic.severity.getSome(s) and s.ord != severity:
            continue

          let selection = diagnostic.selection

          if selection.last < cursor:
            if i == offset:
              if includeAfter:
                return selection
              else:
                return (selection.first, self.doMoveCursorColumn(selection.last, -1, wrap = false))
            inc i

  let nextSearchStart = (self.lineCount, 0)
  if cursor != nextSearchStart:
    let wrapped = self.getPrevDiagnostic(nextSearchStart, severity, offset - i,
      includeAfter=includeAfter, wrap=wrap)
    if not wrapped.isEmpty:
      return wrapped
  return cursor.toSelection

proc getNextDiagnostic*(self: TextDocumentEditor, cursor: Cursor, severity: int = 0, offset: int = 0, includeAfter: bool = true, wrap: bool = true): Selection =

  self.document.resolveDiagnosticAnchors()

  var i = 0
  for line in cursor.line..<self.document.numLines:
    for diagnosticsData in self.document.diagnosticsPerLS.mitems:
      diagnosticsData.diagnosticsPerLine.withValue(line, val):
        for diagnosticIndex in val[]:
          if diagnosticIndex > diagnosticsData.currentDiagnostics.high:
            continue

          let diagnostic {.cursor.} = diagnosticsData.currentDiagnostics[diagnosticIndex]
          if diagnostic.removed:
            continue

          if severity != 0 and diagnostic.severity.getSome(s) and s.ord != severity:
            continue

          let selection = diagnostic.selection

          if cursor < selection.first:
            if i == offset:
              if includeAfter:
                return selection
              else:
                return (selection.first, self.doMoveCursorColumn(selection.last, -1, wrap = false))
            inc i

  if cursor != (0, 0):
    let wrapped = self.getNextDiagnostic((0, 0), severity, offset - i,
      includeAfter=includeAfter, wrap=wrap)
    if not wrapped.isEmpty:
      return wrapped
  return cursor.toSelection

proc closeDiff*(self: TextDocumentEditor) =
  if self.diffEditor.isNil:
    return
  self.showDiff = false
  joinTextChunkJobs(cast[pointer](self))
  joinTextChunkJobs(cast[pointer](self.diffEditor))
  self.displayMap.diffMap.clear()

  self.cursorHistories.setLen(0)
  let diffEditor = self.diffEditor
  let diffDocument = diffEditor.document
  self.diffEditor = nil
  self.diffEditorActive = false
  diffEditor.onMarkedDirty.unsubscribe(self.onDiffEditorDirtyHandle)
  diffEditor.diffParent = nil
  diffEditor.deinit()
  if diffDocument.isNotNil:
    diffDocument.deinit()
  self.diffTarget = ""
  self.markDirty()

proc ensureDiffEditor(self: TextDocumentEditor): TextDocumentEditor =
  ## Creates the independent editor for the old side of the diff if it doesn't exist yet.
  if self.diffEditor.isNotNil:
    return self.diffEditor

  let diffDocument = newTextDocument(self.services, language=self.document.languageId.some, createLanguageServer = false)
  diffDocument.usage = "text-diff"
  let diffEditor = newTextEditor(diffDocument, self.services, newJexObject())
  diffEditor.usage = "text-diff"
  diffEditor.renderHeader = false
  diffEditor.diffParent = self
  self.diffEditor = diffEditor

  # The old side follows the current side's scroll position, so a scroll request made while
  # setting it up (e.g. to its initial cursor) would scroll the whole diff view to the top.
  if diffEditor.textEditorComponent != nil:
    diffEditor.textEditorComponent.nuiPendingScrollTo = none(tuple[point: Point, center: bool, centerOffscreen: bool, snap: bool])
    diffEditor.textEditorComponent.nuiPendingScrollToY = none(tuple[point: Point, yOffset: float])
    diffEditor.textEditorComponent.nuiPendingScrollToX = Point.none
  # The diff editor isn't part of a view, so forward render requests to the main editor.
  self.onDiffEditorDirtyHandle = diffEditor.onMarkedDirty.subscribe () => self.onMarkedDirty.invoke()
  discard diffEditor.displayMap.wrapMap.onUpdated.subscribe (args: (WrapMap, WrapMapSnapshot)) => self.handleWrapMapUpdated(args[0], args[1])
  discard diffEditor.displayMap.onUpdated.subscribe (args: (DisplayMap, DisplayMapSnapshot)) => self.handleDisplayMapUpdated(args[0], args[1])
  discard diffEditor.displayMap.diffMap.onInlineDiffsUpdated.subscribe (args: (DiffMap,)) => self.markDirty()
  return diffEditor

proc getPrevChange*(self: TextDocumentEditor, cursor: Cursor): Selection =
  if self.diffChanges.isNone:
    return cursor.toSelection

  for i in countdown(self.diffChanges.get.high, 0):
    if self.diffChanges.get[i].target.first < cursor.line:
      return (self.diffChanges.get[i].target.first, 0).toSelection

  return cursor.toSelection

proc getNextChange*(self: TextDocumentEditor, cursor: Cursor): Selection =
  if self.diffChanges.isNone:
    return cursor.toSelection

  for mapping in self.diffChanges.get:
    if mapping.target.first > cursor.line:
      return ((mapping.target.first, 0), (mapping.target.last, 0))

  return cursor.toSelection

proc updateDiffLinesAsync(self: TextDocumentEditor) {.async.} =
  if self.diffDocument == nil:
    return

  var changes = await diffRopeLinesAsync(self.diffDocument.rope, self.document.rope)
  if self.diffDocument == nil or self.document == nil:
    return

  self.diffChanges = some(changes.ensureMove)

  self.displayMap.diffMap.update(self.diffChanges, self.diffDisplayMap.wrapMap.snapshot, reverse = true)
  self.diffDisplayMap.diffMap.update(self.diffChanges, self.displayMap.wrapMap.snapshot, reverse = false)
  self.markDirty()

proc updateDiffAsync*(self: TextDocumentEditor, gotoFirstDiff: bool = false, force: bool = false) {.async.} =
  try:
    if self.document.isNil:
      return

    inc self.diffRevision
    let revision = self.diffRevision

    let localizedPath = self.document.localizedPath
    let vcs = self.vcs.getVcsForFile(localizedPath).getOr:
      log lvlWarn, fmt"[updateDiffAsync] File is not part of any vcs: '{localizedPath}'"
      return

    log lvlInfo, fmt"Diff document '{localizedPath}', vcs: {vcs.name} '{vcs.root}', diffTarget: '{self.diffTarget}'"

    var relPath = localizedPath
    relPath.removePrefix(vcs.root)
    relPath.removePrefix("/")

    if self.document.isNil or self.diffRevision > revision or not self.showDiff:
      return

    if self.diffTarget != "":
      var diffContent = Rope.new("")
      await self.vfs.readRope(self.diffTarget, diffContent.addr)

      if self.document.isNil or self.diffRevision > revision or not self.showDiff:
        return

      discard self.ensureDiffEditor()

      self.diffChanges = some(diffLines(diffContent, self.document.rope))
      self.diffDocument.languageId = self.document.languageId
      self.diffDocument.readOnly = true
      self.diffDocument.filename = self.diffTarget
      self.diffEditor.withoutScrollRequest:
        self.diffDocument.content = diffContent
    elif self.document.staged:
      let committedFileContent = vcs.getCommittedFileContent(relPath).await
      if self.document.isNil or self.diffRevision > revision or not self.showDiff:
        return

      let stagedFileContent = vcs.getStagedFileContent(relPath).await
      if self.document.isNil or self.diffRevision > revision or not self.showDiff:
        return

      let changes = vcs.getFileChanges(relPath, staged = true).await
      if self.document.isNil or self.diffRevision > revision or not self.showDiff:
        return

      # Note: this currently clears the diff document
      self.withoutScrollRequest:
        self.document.content = stagedFileContent

      discard self.ensureDiffEditor()

      self.diffChanges = changes
      self.diffDocument.languageId = self.document.languageId
      self.diffDocument.readOnly = true
      self.diffEditor.withoutScrollRequest:
        self.diffDocument.content = committedFileContent

    else:
      let stagedFileContent = vcs.getStagedFileContent(relPath).await
      if self.document.isNil or self.diffRevision > revision or not self.showDiff:
        return

      let changes = vcs.getFileChanges(relPath, staged = false).await
      if self.document.isNil or self.diffRevision > revision or not self.showDiff:
        return

      discard self.ensureDiffEditor()

      self.diffChanges = changes
      self.diffDocument.languageId = self.document.languageId
      self.diffDocument.readOnly = true
      self.diffEditor.withoutScrollRequest:
        self.diffDocument.content = stagedFileContent

    assert self.diffDocument.isNotNil
    self.diffEditor.withoutScrollRequest:
      self.diffEditor.displayMap.setBuffer(self.diffDocument.buffer.snapshot.clone())
    self.displayMap.diffMap.update(self.diffChanges, self.diffDisplayMap.wrapMap.snapshot, reverse = true)
    self.diffDisplayMap.diffMap.update(self.diffChanges, self.displayMap.wrapMap.snapshot, reverse = false)

    if gotoFirstDiff and self.diffChanges.getSome(changes) and changes.len > 0:
      self.selection = (changes[0].target.first, 0).toSelection
      self.updateTargetColumn(Last)
      self.centerCursor(self.selection.last, snap = true)

    self.cursorHistories.setLen(0)
    self.markDirty()

  except CatchableError as e:
    log lvlWarn, &"Failed to update diff: {e.msg}"

proc rerender*(self: TextDocumentEditor) =
  self.markDirty()

proc clearOverlays*(self: TextDocumentEditor, id: int = -1) =
  self.displayMap.overlay.clear(id)
  self.markDirty()

proc addOverlay*(self: TextDocumentEditor, selection: Selection, text: string, id: int, scope: string, bias: Bias, renderId: int64 = 0, location: overlay_map.OverlayRenderLocation = overlay_map.OverlayRenderLocation.Inline) =
  self.displayMap.overlay.addOverlay(selection.toRange, text, id, scope, bias, renderId, location)
  self.markDirty()

proc startDiff*(self: TextDocumentEditor, diffTarget: string = "", gotoFirstDiff: bool = false, staged: bool = false) =
  self.showDiff = true
  self.diffTarget = diffTarget
  if self.document != nil:
    self.document.staged = staged
  asyncSpawn self.updateDiffAsync(gotoFirstDiff)

proc updateDiff*(self: TextDocumentEditor, gotoFirstDiff: bool = false) =
  if self.document.isNil:
    return
  self.showDiff = true
  if self.diffTarget == "":
    if self.document.filename.startsWith("git://"):
      var subPath = self.document.filename
      subPath.removePrefix("git://")
      var repo = "@"
      var commit = ""
      if (let i = subPath.find("/"); i != -1):
        repo = subPath[0..<i]
        subPath = subPath[(i + 1)..^1]
      if (let i = subPath.find("/"); i != -1):
        commit = subPath[0..<i]
        subPath = subPath[(i + 1)..^1]

      var targetCommit = ""
      if commit == "staged":
        targetCommit = "HEAD"
      elif commit.startsWith("stash@{"):
        targetCommit = "HEAD"
      elif commit == "HEAD":
        targetCommit = "HEAD~"
      elif commit != "":
        targetCommit = commit & "~"
      else:
        targetCommit = "staged"

      self.diffTarget = &"git://{repo}/{targetCommit}/{subPath}"

  asyncSpawn self.updateDiffAsync(gotoFirstDiff)

proc revertSelectedAsync*(self: TextDocumentEditor, inclusiveEnd: bool = false) {.async: (raises: []).} =
  try:
    if self.diffDocument.isNil or self.diffChanges.isNone:
      return

    let autoReloadEnabled = self.document.config.getTextAutoReload()
    if autoReloadEnabled:
      self.document.enableAutoReload(false)
    defer:
      if autoReloadEnabled:
        self.document.enableAutoReload(true)

    var selection = self.selection.normalized
    if inclusiveEnd:
      selection.last = self.doMoveCursorColumn(selection.last, 1)

    log lvlInfo, &"Revert ranges {selection}"

    let ropeOld = self.diffDocument.rope.clone()
    var ropeDiff: RopeDiff[Point]

    for mapping in self.diffChanges.get:
      var rangeOld: Range[Point]
      var rangeNew: Range[Point]
      rangeOld.a.row = mapping.source.first.uint32
      rangeOld.b.row = mapping.source.last.uint32
      rangeNew.a.row = mapping.target.first.uint32
      rangeNew.b.row = mapping.target.last.uint32

      var text = Rope.new("")
      for line in mapping.lines:
        text.add line
        text.add "\n"

      if rangeNew.a <= selection.last.toPoint and rangeNew.b >= selection.first.toPoint:
        ropeDiff.edits.add (rangeNew, rangeOld, ropeOld.slice(rangeOld))

    let selections = ropeDiff.edits.mapIt(it.old.toSelection)
    let texts = ropeDiff.edits.mapIt(it.text)
    discard self.document.edit(selections, self.selections, texts)
    await self.document.saveAsync()
    if self.document.isNil:
      return

    asyncSpawn self.updateDiffAsync()
  except CatchableError as e:
    log lvlError, &"Failed to revert the selected change: {e.msg}"

proc unstageSelectedAsync*(self: TextDocumentEditor, inclusiveEnd: bool = false) {.async: (raises: []).} =
  try:
    if self.diffDocument.isNil or self.diffChanges.isNone:
      return

    let autoReloadEnabled = self.document.config.getTextAutoReload()
    if autoReloadEnabled:
      self.document.enableAutoReload(false)
    defer:
      if autoReloadEnabled:
        self.document.enableAutoReload(true)

    var selection = self.selection.normalized
    if inclusiveEnd:
      selection.last = self.doMoveCursorColumn(selection.last, 1)

    log lvlInfo, &"Revert ranges {selection}"

    let ropeOld = self.diffDocument.rope.clone()
    var ropeDiff: RopeDiff[Point]

    for mapping in self.diffChanges.get:
      var rangeOld: Range[Point]
      var rangeNew: Range[Point]
      rangeOld.a.row = mapping.source.first.uint32
      rangeOld.b.row = mapping.source.last.uint32
      rangeNew.a.row = mapping.target.first.uint32
      rangeNew.b.row = mapping.target.last.uint32
      rangeOld.a = min(rangeOld.a, ropeOld.endPoint)
      rangeOld.b = min(rangeOld.b, ropeOld.endPoint)

      var text = Rope.new("")
      for line in mapping.lines:
        text.add line
        text.add "\n"

      if rangeNew.a <= selection.last.toPoint and rangeNew.b >= selection.first.toPoint:
        # todo
        discard

      else:
        ropeDiff.edits.add (rangeOld, rangeNew, text.slice(Point))

    let new = ropeOld.slice(Point).apply(ropeDiff)
    let filename = self.getFileName().extractFilename
    let backupPath = &"ws0://temp/git/backup.{filename}"
    let originalPath = self.document.filename
    let originalPathLocalized = self.document.localizedPath
    let backupPathLocalized = self.vfs.localize(backupPath)
    if self.vcs.getVcsForFile(originalPathLocalized).getSome(vcs):
      log lvlInfo, &"backup {originalPath} to {backupPath}"
      await self.vfs.copyFile(originalPathLocalized, backupPathLocalized)
      if self.vfs.isNil:
        return

      await self.vfs.write(originalPath, new)
      if self.vfs.isNil:
        return

      discard await vcs.stageFile(originalPathLocalized)
      if self.vfs.isNil:
        return

      log lvlInfo, &"restore backup {backupPath} -> {originalPath}"
      await self.vfs.copyFile(backupPathLocalized, originalPathLocalized)
      if self.vfs.isNil:
        return

      discard await self.vfs.delete(backupPath)
      if self.vfs.isNil:
        return

      asyncSpawn self.updateDiffAsync()
  except CatchableError as e:
    log lvlError, &"Failed to unstage the selected change: {e.msg}"

proc stageSelectedAsync*(self: TextDocumentEditor, inclusiveEnd: bool = false) {.async: (raises: []).} =
  try:
    if self.diffDocument.isNil or self.diffChanges.isNone:
      return

    let autoReloadEnabled = self.document.config.getTextAutoReload()
    if autoReloadEnabled:
      self.document.enableAutoReload(false)
    defer:
      if autoReloadEnabled:
        self.document.enableAutoReload(true)

    var selection = self.selection.normalized
    if inclusiveEnd:
      selection.last = self.doMoveCursorColumn(selection.last, 1)

    log lvlInfo, &"Stage ranges {selection}"

    var ropeDiff: RopeDiff[Point]

    let stagedRope = self.diffDocument.rope.clone()

    for mapping in self.diffChanges.get:
      var rangeOld: Range[Point]
      var rangeNew: Range[Point]
      rangeOld.a.row = mapping.source.first.uint32
      rangeOld.b.row = mapping.source.last.uint32
      rangeNew.a.row = mapping.target.first.uint32
      rangeNew.b.row = mapping.target.last.uint32
      # The staged text may lack the trailing newline git's hunks assume, so clamp to the real end
      let endOld = stagedRope.endPoint
      rangeOld.a = min(rangeOld.a, endOld)
      rangeOld.b = min(rangeOld.b, endOld)
      # Inserting after a last line without a newline needs a separator
      let insertAfterUnterminatedLine = rangeOld.a == endOld and endOld.column > 0

      if rangeNew.a <= selection.last.toPoint and rangeNew.b >= selection.first.toPoint:
        var rangeNewClamped = rangeNew
        rangeNewClamped.a = max(rangeNew.a, selection.first.toPoint)
        rangeNewClamped.b = min(rangeNew.b, selection.last.toPoint)

        var text = Rope.new("")
        for line in mapping.lines:
          text.add line
          text.add "\n"

        let rangeNewRel = (rangeNewClamped.a - rangeNew.a).toPoint...(rangeNewClamped.b - rangeNew.a).toPoint
        if selection.isEmpty or (selection.first.toPoint <= rangeNew.a and selection.last.toPoint >= rangeNew.b):
          var textFull = Rope.new("")
          if insertAfterUnterminatedLine:
            textFull.add "\n"
          textFull.add text.toRope()
          ropeDiff.edits.add (rangeOld, rangeNew, textFull.slice(Point))

        else:
          let textOld = stagedRope.slice(rangeOld)
          let diff = diff(textOld, text.slice(Point))
          let rangeOldRel = diff.newToOld(rangeNewRel)
          let rangeOldClamped = rangeOld.a + rangeOldRel

          var textClamped = Rope.new("")
          if rangeOldClamped.a == endOld and endOld.column > 0:
            textClamped.add "\n"
          textClamped.add text.slice(rangeNewRel).toRope()

          ropeDiff.edits.add (rangeOldClamped, rangeNewClamped, textClamped.slice(Point))

    let new = self.diffDocument.rope.slice(Point).apply(ropeDiff)
    let filename = self.getFileName().extractFilename
    let backupPath = &"ws0://temp/git/backup.{filename}"
    let originalPath = self.document.filename
    let originalPathLocalized = self.document.localizedPath
    let backupPathLocalized = self.vfs.localize(backupPath)
    if self.vcs.getVcsForFile(originalPathLocalized).getSome(vcs):
      log lvlInfo, &"backup {originalPath} to {backupPath}"
      await self.vfs.copyFile(originalPathLocalized, backupPathLocalized)
      if self.vfs.isNil:
        return

      await self.vfs.write(originalPath, new)
      if self.vfs.isNil:
        return

      discard await vcs.stageFile(originalPathLocalized)
      if self.vfs.isNil:
        return

      log lvlInfo, &"restore backup {backupPath} -> {originalPath}"
      await self.vfs.copyFile(backupPathLocalized, originalPathLocalized)
      if self.vfs.isNil:
        return

      discard await self.vfs.delete(backupPath)
      if self.vfs.isNil:
        return

      asyncSpawn self.updateDiffAsync()
  except CatchableError as e:
    log lvlError, &"Failed to stage the selected change: {e.msg}"

  # this tries to create a patch and apply it to the index directly, but git refuses the patch and the line indices
  # are maybe wrong

  # let stagedPath = &"ws0://temp/git/staged.{filename}"
  # let newPath = &"ws0://temp/git/new.{filename}"
  # let diffPath = &"ws0://temp/git/{filename}.diff"
  # await self.vfs.write(stagedPath, self.diffDocument.rope.clone())
  # await self.vfs.write(newPath, new)

  # let workspaceRoot = self.vfs.localize("ws0://")

  # let pathA = self.vfs.localize(stagedPath)
  # let pathB = self.vfs.localize(newPath)
  # let gitDiff = await runProcessAsyncOutput("git", @["diff", "--no-index", "-U0", pathA, pathB])

  # let originalPath = self.document.localizedPath.relativePath(workspaceRoot).catch(self.document.localizedPath)
  # var patch = gitDiff.output.replace(pathA, originalPath).replace(pathB, originalPath)
  # let nl1 = patch.find("\n")
  # let nl2 = patch.find("\n", nl1 + 1)
  # if nl2 > 0:
  #   patch = patch[nl2+1..^1]
  # await self.vfs.write(diffPath, patch)

  # let gitApply = await runProcessAsyncOutput("git", @["apply", "--cached", "-v", self.vfs.localize(diffPath)])
  # echo &"git apply -> \n{gitApply.output}\n--------\n{gitApply.err}\n=============="
  # asyncSpawn self.updateDiffAsync()

proc revertSelected*(self: TextDocumentEditor, inclusiveEnd: bool = false) =
  asyncSpawn self.revertSelectedAsync(inclusiveEnd)

proc stageSelected*(self: TextDocumentEditor, inclusiveEnd: bool = false) =
  if self.document.staged:
    asyncSpawn self.unstageSelectedAsync(inclusiveEnd)
  else:
    asyncSpawn self.stageSelectedAsync(inclusiveEnd)

proc stageFileAsync(self: TextDocumentEditor): Future[void] {.async.} =
  if self.vcs.getVcsForFile(self.document.filename).getSome(vcs):
    discard await vcs.stageFile(self.document.localizedPath)

    if self.diffDocument.isNotNil:
      asyncSpawn self.updateDiffAsync()

proc stageFile*(self: TextDocumentEditor) =
  asyncSpawn self.stageFileAsync()

proc format*(self: TextDocumentEditor) =
  asyncSpawn self.document.format(runOnTempFile = true)

proc checkoutFileAsync*(self: TextDocumentEditor, saveAfterwards: bool = false) {.async.} =
  if self.document.isNil:
    return

  let path = self.document.localizedPath
  let vcs = self.vcs.getVcsForFile(path).getOr:
    log lvlError, fmt"No vcs assigned to document '{path}'"
    return

  let res = await vcs.checkoutFile(path)
  if self.document.isNil:
    return

  log lvlInfo, &"Checkout result: {res}"

  self.document.setReadOnly(self.vfs.getFileAttributes(path).await.mapIt(not it.writable).get(false))
  asyncSpawn self.document.save()
  self.markDirty()

proc checkoutFile*(self: TextDocumentEditor, saveAfterwards: bool = false) =
  asyncSpawn self.checkoutFileAsync(saveAfterwards)

proc addFileVcs*(self: TextDocumentEditor) =
  asyncSpawn self.document.addFileVcsAsync(prompt = false)

# todo
proc addNextFindResultToSelection*(self: TextDocumentEditor, includeAfter: bool = true, wrap: bool = true) =
  self.selections = self.selections &
    @[self.getNextFindResult(self.selection.last, includeAfter=includeAfter)]

# todo
proc addPrevFindResultToSelection*(self: TextDocumentEditor, includeAfter: bool = true, wrap: bool = true) =
  self.selections = self.selections &
    @[self.getPrevFindResult(self.selection.first, includeAfter=includeAfter)]

# todo
proc setAllFindResultToSelection*(self: TextDocumentEditor) =
  self.searchComponent.updateSearchResults()

  var selections: seq[Selection] = @[]
  for s in self.searchComponent.searchResults:
    selections.add s.toSelection
  if selections.len > 0:
    self.selections = selections

# todo
proc moveCursorVisualLine*(self: TextDocumentEditor, distance: int, cursor: SelectionCursor = SelectionCursor.Config, all: bool = true, wrap: bool = true, includeAfter: bool = true) =

  var minLine = int.high
  var maxLine = int.low
  for s in self.selections:
    minLine = min(minLine, s.last.line)
    maxLine = max(maxLine, s.last.line)

  proc doMoveCursor(self: TextDocumentEditor, cursor: Cursor, offset: int,
      wrap: bool = true, includeAfter: bool = true): Cursor =
    let targetColumn = if maxLine - minLine + 1 < self.selections.len:
      self.displayMap.toDisplayPoint(cursor.toPoint).column.int
    else:
      self.textEditorComponent.targetColumn
    self.doMoveCursorVisualLine(cursor, offset, wrap, includeAfter, targetColumn.some)
  self.moveCursor(cursor, doMoveCursor, distance, all, wrap, includeAfter)

# todo
proc moveCursorVisualPage*(self: TextDocumentEditor, distance: float, cursor: SelectionCursor = SelectionCursor.Config, all: bool = true, wrap: bool = true, includeAfter: bool = true) =

  let visibleLines = self.screenLineCount()
  let linesToMove = int(visibleLines.float * distance)
  self.moveCursorVisualLine(linesToMove, cursor, all, wrap, includeAfter)

# todo
proc moveCursorLineCenter*(self: TextDocumentEditor, cursor: SelectionCursor = SelectionCursor.Config, all: bool = true) =
  self.moveCursor(cursor, doMoveCursorLineCenter, 0, all)
  self.updateTargetColumn(cursor)

# todo
proc moveCursorCenter*(self: TextDocumentEditor, cursor: SelectionCursor = SelectionCursor.Config, all: bool = true) =
  self.moveCursor(cursor, doMoveCursorCenter, 0, all)

proc scrollToCursor*(self: TextDocumentEditor, cursor: SelectionCursor = SelectionCursor.Config,
    margin: Option[float] = float.none, scrollBehaviour: Option[ScrollBehaviour] = ScrollBehaviour.none, relativePosition: float = 0.5) =
  self.scrollToCursor(self.getCursor(cursor), margin, scrollBehaviour, relativePosition)

proc setNextScrollBehaviour*(self: TextDocumentEditor, scrollBehaviour: ScrollBehaviour) =
  self.nextScrollBehaviour = scrollBehaviour.some

proc setDefaultSnapBehaviour*(self: TextDocumentEditor, snapBehaviour: ScrollSnapBehaviour) =
  self.defaultSnapBehaviour = snapBehaviour

proc setCursorScrollOffset*(self: TextDocumentEditor, offset: float, cursor: SelectionCursor = SelectionCursor.Config) =
  self.textEditorComponent.requestNuiScrollToY(self.getCursor(cursor).toPoint, offset)
  self.markDirty()

proc setCursorScrollOffset*(self: TextDocumentEditor, cursor: Cursor, offset: float) =
  self.textEditorComponent.requestNuiScrollToY(cursor.toPoint, offset * self.platform.totalLineHeight)
  self.markDirty()

proc getContentBounds*(self: TextDocumentEditor): Vec2 =
  # todo
  return self.lastContentBounds.wh

proc centerCursor*(self: TextDocumentEditor, cursor: SelectionCursor = SelectionCursor.Config, snap: bool = false) =
  self.centerCursor(self.getCursor(cursor), snap = snap)

proc reloadTreesitter*(self: TextDocumentEditor) =
  ## Reload the treesitter parser and queries for the language of the current document.
  log(lvlInfo, "reloadTreesitter")

  unloadTreesitterLanguage(self.document.languageId)
  for editor in self.editors.allEditors:
    if editor.currentDocument of TextDocument:
      let doc = editor.currentDocument.TextDocument
      if doc.languageId == self.document.languageId:
        doc.reloadTreesitterLanguage()

proc clearTreesitterTrees*(self: TextDocumentEditor) =
  for editor in self.editors.allEditors:
    if editor.currentDocument of TextDocument:
      let doc = editor.currentDocument.TextDocument
      doc.treesitterComponent.syntaxMap.resetTree(self.document.rope)

proc getCommandCount*(self: TextDocumentEditor): int =
  return self.commandComponent.commandCount

proc setCommandCount*(self: TextDocumentEditor, count: int) =
  self.commandComponent.commandCount = count

proc setCommandCountRestore*(self: TextDocumentEditor, count: int) =
  self.commandComponent.commandCountRestore = count

proc updateCommandCount*(self: TextDocumentEditor, digit: int) =
  self.commandComponent.commandCount = self.commandComponent.commandCount * 10 + digit

proc runAction*(self: TextDocumentEditor, action: string, args: JsonNode): Option[JsonNode] {.gcsafe.} =
  # echo "runAction ", action, ", ", $args
  return self.handleAction(action, args.mapIt($it).join(" "), record=false)

proc findWordBoundary*(self: TextDocumentEditor, cursor: Cursor): Selection =
  self.document.findWordBoundary(cursor)

proc extendSelectionWithMove*(self: TextDocumentEditor, selection: Selection, move: string, count: int = 0): Selection =
  result = self.getSelectionForMove(selection.first, move, count) or
    self.getSelectionForMove(selection.last, move, count)
  if selection.isBackwards:
    result = result.reverse

proc applyMoveFallback(self: TextDocumentEditor, move: string, selections: openArray[Selection], count: int, largs: openArray[LispVal], env: Env): seq[Selection] =
  if self.moveDatabase.debugMoves:
    debugf"applyMoveFallback {move}, {count}, {@largs}, {env.env}"

  let includeEol = true

  let cursorSelector = self.config.get(self.getContextWithMode("editor.text.cursor.movement"), SelectionCursor.Both)

  var move = move
  var args: JsonNode = nil
  var argsString = ""
  var hasArgs = false
  var parsedArgs = false
  let argsStart = move.find(" ")
  if argsStart > 0:
    hasArgs = true
    argsString = move[(argsStart + 1)..^1]
    move = move[0..<argsStart]

  proc parseArgs(move: var string, args: var JsonNode) =
    parsedArgs = true
    if hasArgs:
      try:
        args = newJArray()
        for a in newStringStream(argsString).parseJsonFragments():
          args.add a
      except CatchableError as e:
        log lvlWarn, &"getSelectionsForMove: '{move}', Failed to parse args: {e.msg}"

  template getArg(index: int, typ: untyped, default: untyped): untyped =
    block:
      if not parsedArgs:
        parseArgs(move, args)

      if args != nil and index < args.len:
        try:
          args[index].to(typ)
        except CatchableError as e:
          log lvlWarn, "In move '" & move & "': Failed to convert argument " & $index & " to typ " & $typ & ": " & e.msg
          default
      else:
        default

  try:
    case move
    of "word":
      return selections.mapIt(self.findWordBoundary(it.last))

    of "page":
      let linesToMove = int(self.screenLineCount() * count div 100)
      return selections.mapIt(self.doMoveCursorLine(it.last, linesToMove, false, includeEol).toSelection(it, cursorSelector))

    of "prev-search-result":
      let count = getArg(0, int, 0)
      let wrap = getArg(1, bool, true)
      result = selections.mapIt(self.getPrevFindResult(it.last, count, includeEol, wrap))

    of "next-search-result":
      let count = getArg(0, int, 0)
      let wrap = getArg(1, bool, true)
      result = selections.mapIt(self.getNextFindResult(it.last, count, includeEol, wrap))

    of "search-results":
      result = self.searchComponent.searchResults.mapIt(it.toSelection)

    of "prev-change":
      result = selections.mapIt(self.getPrevChange(it.last))

    of "next-change":
      result = selections.mapIt(self.getNextChange(it.last))

    of "prev-diagnostic":
      let severity = getArg(0, int, 0)
      let count = getArg(1, int, 0)
      let wrap = getArg(2, bool, true)
      result = selections.mapIt(self.getPrevDiagnostic(it.last, severity, count, includeEol, wrap))

    of "next-diagnostic":
      let severity = getArg(0, int, 0)
      let count = getArg(1, int, 0)
      let wrap = getArg(2, bool, true)
      result = selections.mapIt(self.getNextDiagnostic(it.last, severity, count, includeEol, wrap))

    of "next-tab-stop":
      result = @selections
      if self.snippetComponent.currentSnippetData.isNone:
        return

      var foundTabStop = false
      while self.snippetComponent.currentSnippetData.get.currentTabStop < self.snippetComponent.currentSnippetData.get.highestTabStop:
        self.snippetComponent.currentSnippetData.get.currentTabStop.inc
        self.snippetComponent.currentSnippetData.get.tabStopAnchors.withValue(self.snippetComponent.currentSnippetData.get.currentTabStop, val):
          result = self.resolveAnchors(val[])
          foundTabStop = true
          break

      if not foundTabStop:
        self.snippetComponent.currentSnippetData.get.currentTabStop = 0
        result = self.resolveAnchors(self.snippetComponent.currentSnippetData.get.tabStopAnchors[0])

    of "prev-tab-stop":
      result = @selections
      if self.snippetComponent.currentSnippetData.isNone:
        return

      if self.snippetComponent.currentSnippetData.get.currentTabStop == 0:
        self.snippetComponent.currentSnippetData.get.currentTabStop = self.snippetComponent.currentSnippetData.get.highestTabStop
        self.snippetComponent.currentSnippetData.get.tabStopAnchors.withValue(self.snippetComponent.currentSnippetData.get.currentTabStop, val):
          result = self.resolveAnchors(val[])
        return

      while self.snippetComponent.currentSnippetData.get.currentTabStop > 1:
        self.snippetComponent.currentSnippetData.get.currentTabStop.dec
        self.snippetComponent.currentSnippetData.get.tabStopAnchors.withValue(self.snippetComponent.currentSnippetData.get.currentTabStop, val):
          result = self.resolveAnchors(val[])
          break

    of "context-lines":
      let kind = if largs.len > 0:
        largs[0].toJson.jsonTo(string)
      else:
        ""
      let r = re(kind)
      let contextLines = self.contextLineComponent.getContextLines()
      for line in contextLines:
        if kind.len > 0 and not line.kindName.match(r):
          continue
        result.add line.lineRange.toSelection

    of "ts-text-object", "ts":
      let capture = if largs.len > 0:
        largs[0].toJson.jsonTo(string)
      else:
        ""
      let captureMove = if largs.len > 1:
        largs[1]
      else:
        parseLisp("(combine)")

      if self.document.treesitterComponent.textObjectsQuery != nil and not self.document.tsTree.isNil:
        for s in selections:
          for captures in self.document.treesitterComponent.textObjectsQuery.query(self.document.tsTree, s):
            var captureSelections = newSeqOfCap[Selection](captures.len)
            if self.moveDatabase.debugMoves:
              debugf"move 'ts' {move}: {captures.len} captures"
            for (node, nodeCapture) in captures:
              if capture == "" or capture == nodeCapture:
                var sel = node.getRange().toSelection
                captureSelections.add sel
                if self.moveDatabase.debugMoves:
                  debugf"    {sel}"

            let captureSelectionsTransformed = self.moveDatabase.applyMove(self.displayMap, captureMove, captureSelections, env, self.moveFallbacks)

            result.add captureSelectionsTransformed

    of "ts-tags-next":
      let capture = if largs.len > 0:
        largs[0].toJson.jsonTo(string)
      else:
        ""
      let captureMove = if largs.len > 1:
        largs[1]
      else:
        parseLisp("(first)")

      let captureRegex = re(capture)

      if self.document.treesitterComponent.tagsQuery != nil and not self.document.tsTree.isNil:
        for s in selections:
          let queryRange = (s.normalized.last, self.document.rope.endPoint.toCursor)
          for captures in self.document.treesitterComponent.tagsQuery.query(self.document.tsTree, queryRange):
            var captureSelections = newSeqOfCap[Selection](captures.len)
            if self.moveDatabase.debugMoves:
              debugf"move 'ts' {move}: {captures.len} captures"
            for (node, nodeCapture) in captures:
              if capture == "" or nodeCapture.match(captureRegex):
                var sel = node.getRange().toSelection
                captureSelections.add sel
                if self.moveDatabase.debugMoves:
                  debugf"    {sel}"

            let captureSelectionsTransformed = self.moveDatabase.applyMove(self.displayMap, captureMove, captureSelections, env, self.moveFallbacks)

            result.add captureSelectionsTransformed
      if result.len == 0:
        result = @selections

    of "ts-tags-prev":
      let capture = if largs.len > 0:
        largs[0].toJson.jsonTo(string)
      else:
        ""
      let captureMove = if largs.len > 1:
        largs[1]
      else:
        parseLisp("(last)")

      let captureRegex = re(capture)

      if self.document.treesitterComponent.tagsQuery != nil and not self.document.tsTree.isNil:
        for s in selections:
          let queryRange = ((0, 0).Cursor, s.normalized.first)
          for captures in self.document.treesitterComponent.tagsQuery.query(self.document.tsTree, queryRange):
            var captureSelections = newSeqOfCap[Selection](captures.len)
            if self.moveDatabase.debugMoves:
              debugf"move 'ts' {move}: {captures.len} captures"
            for (node, nodeCapture) in captures:
              if capture == "" or nodeCapture.match(captureRegex):
                var sel = node.getRange().toSelection
                captureSelections.add sel
                if self.moveDatabase.debugMoves:
                  debugf"    {sel}"

            let captureSelectionsTransformed = self.moveDatabase.applyMove(self.displayMap, captureMove, captureSelections, env, self.moveFallbacks)

            result.add captureSelectionsTransformed
      if result.len == 0:
        result = @selections

    else:
      return self.document.applyMoveFallback(move, selections, count, largs, env)

  except CatchableError as e:
    log lvlWarn, &"Failed to apply move '{move}': {e.msg}"
    return @selections

proc getSelectionsForMove*(self: TextDocumentEditor, selections: openArray[Selection], move: string,
    count: int = 0, includeEol: bool = true, wrap: bool = true, options: JsonNode = nil): seq[Selection] =
  var env = Env()
  env["screen-lines"] = newNumber(self.screenLineCount())
  env["target-column"] = newNumber(self.textEditorComponent.targetColumn)
  env["count"] = newNumber(count)
  env["include-eol"] = newBool(includeEol)
  env["wrap"] = newBool(wrap)
  env["ts?"] = newBool(not self.document.tsTree.isNil)
  env["ts.to?"] = newBool(self.document.treesitterComponent.textObjectsQuery != nil and not self.document.tsTree.isNil)
  defer:
    env.clear()

  proc readOptions(env: var Env, options: JsonNode) =
    if options.kind == JObject:
      for (key, val) in options.fields.pairs:
        try:
          env[key] = val.jsonTo(LispVal)
        except CatchableError as e:
          log lvlError, "Failed to convert option " & key & " = " & $val & " to lisp value: " & e.msg
    else:
      log lvlError, "Invalid move options, expected object: " & $options

  if options != nil:
    if options.kind == JArray:
      for o in options.elems:
        env.readOptions(o)
    else:
      env.readOptions(options)

  return self.moveDatabase.applyMove(self.displayMap, move, selections, self.moveFallbacks, env)

proc getSelectionForMove*(self: TextDocumentEditor, cursor: Cursor, move: string,
    count: int = 0, includeEol: bool = true): Selection =
  let selections = self.getSelectionsForMove([cursor.toSelection], move, count, includeEol)
  if selections.len > 0:
    return selections[0]
  else:
    return cursor.toSelection
  # defer:
  #   debugf"getSelectionForMove '{move}', {cursor} -> {result}"
  # case move

  # of "line-back":
  #   let first = if cursor.line > 0 and cursor.column == 0:
  #     (cursor.line - 1, self.document.lineLength(cursor.line - 1))
  #   else:
  #     (cursor.line, 0)
  #   result = (first, (cursor.line, self.document.lineLength(cursor.line)))

proc mapAllOrLast[T](self: openArray[T], all: bool, p: proc(v: T): T {.gcsafe, raises: [].}): seq[T] =
  if all:
    result = self.map p
  else:
    result = @self
    if result.len > 0:
      result[result.high] = p(result[result.high])

proc cursor(self: TextDocumentEditor, selection: Selection, which: SelectionCursor): Cursor =
  case which
  of Config:
    let key = self.getContextWithMode("editor.text.cursor.movement")
    let cursorSelector = self.config.get(key, SelectionCursor.Both)
    return self.cursor(selection, cursorSelector)
  of Both:
    return selection.last
  of First:
    return selection.first
  of Last, LastToFirst:
    return selection.last

proc deleteMove*(self: TextDocumentEditor, move: string, updateTargetColumn: bool = true, options: JsonNode = newJObject()) =
  ## Deletes text based on the current selections.
  ##
  ## `move` specifies which move should be applied to each selection.
  let selections = self.getSelectionsForMove(self.selections, move, 1, true, true, options)
  self.selections = self.document.edit(selections, self.selections, [""])
  self.scrollToCursor(Last)
  if updateTargetColumn:
    self.updateTargetColumn(Last)

proc extendSelectMove*(self: TextDocumentEditor, move: string, inside: bool = false, which: SelectionCursor = SelectionCursor.Config, all: bool = true) =
  let count = self.config.get("text.move-count", 0)

  self.selections = if inside:
    self.selections.mapAllOrLast(all, (s) {.gcsafe, raises: [].} => self.extendSelectionWithMove(s, move, count))
  else:
    self.selections.mapAllOrLast(all, (s) {.gcsafe, raises: [].} => (
      self.getCursor(s, which),
      self.getCursor(self.extendSelectionWithMove(s, move, count), which)
    ))

  self.scrollToCursor(Last)
  self.updateTargetColumn(Last)

proc move*(self: TextDocumentEditor, move: string, updateTargetColumn: bool = true, options: JsonNode = newJObject()) =
  self.selections = self.getSelectionsForMove(self.selections, move, 1, true, true, options)
  self.scrollToCursor(Last)
  if updateTargetColumn:
    self.updateTargetColumn(Last)

proc getSearchQuery*(self: TextDocumentEditor): string =
  return self.searchComponent.searchQuery

proc setSearchQuery*(self: TextDocumentEditor, query: string, escapeRegex: bool = false, prefix: string = "", suffix: string = "", useMoveSearch: bool = false): bool =
  return self.searchComponent.setSearchQuery(query, escapeRegex, prefix, suffix, useMoveSearch)

proc openSearchBar*(self: TextDocumentEditor, query: string = "", scrollToPreview: bool = true, select: bool = true, useMoveSearch: bool = false) =
  self.searchComponent.openSearchBar(query, scrollToPreview, select, useMoveSearch)

proc setSearchQueryFromMove*(self: TextDocumentEditor, move: string, count: int = 0, prefix: string = "", suffix: string = ""): Selection =
  let selection = self.getSelectionForMove(self.selection.last, move, count)
  let searchText = self.document.contentString(selection)
  discard self.setSearchQuery(searchText, escapeRegex=true, prefix, suffix)
  return selection

proc toggleDebugMoves*(self: TextDocumentEditor) =
  self.moveDatabase.toggleDebugMoves()

proc toggleLineComment*(self: TextDocumentEditor) =
  self.document.withTransaction:
    self.selections = self.document.toggleLineComment(self.selections)

proc openFileAt(self: TextDocumentEditor, filename: string, location: Option[Selection]) =
  if self.document.filename == filename:
    if location.getSome(location):
      self.selection = location
      self.updateTargetColumn(Last)
      self.centerCursor()
      self.layout.showEditor(self.id.EditorId)

  else:
    let editor = self.layout.openFile(filename)

    if editor.getSome(editor):
      if location.getSome(location):
        if editor == self:
          self.selection = location
          self.updateTargetColumn(Last)
          self.centerCursor()

        elif editor of TextDocumentEditor:
          let textEditor = editor.TextDocumentEditor
          textEditor.targetSelection = location
          textEditor.centerCursor()

    else:
      log lvlError, fmt"Failed to open file '{filename}' at {location}"

proc openLocationFromFinderItem(self: TextDocumentEditor, item: FinderItem) =
  try:
    let (path, location, _, _) = item.parsePathAndLocationFromItemData().getOr:
      log lvlError, fmt"Failed to open location from finder item because of invalid data format. " &
        fmt"Expected path or json object with path property {item}"
      return

    self.openFileAt(path, location.mapIt(it.toSelection))
  except:
    log lvlError, fmt"Failed to parse data from item {item}"

proc encodeFileLocationForFinderItem(path: string, location: Option[Cursor]): string =
  result = $ %*{
    "path": path,
    "line": location.get((0, 0)).line,
    "column": location.get((0, 0)).column,
  }

proc gotoLocationAsync(self: TextDocumentEditor, definitions: seq[Definition], popupSlot: string = ""): Future[void] {.async.} =
  if definitions.len == 1:
    let d = definitions[0]
    self.openFileAt(d.filename, d.location.toSelection.some)

  else:
    var builder = SelectorPopupBuilder()
    builder.scope = "text-lsp-locations".some
    builder.scaleX = 0.85
    builder.scaleY = 0.8
    builder.slot = popupSlot

    var res = newSeq[FinderItem]()
    for i, definition in definitions:
      let relPath = self.workspace.getRelativePathSync(definition.filename).get(definition.filename)
      let (_, name) = definition.filename.splitPath
      res.add FinderItem(
        displayName: name,
        details: @[relPath.splitPath[0]],
        data: encodeFileLocationForFinderItem(definition.filename, definition.location.some),
      )

    builder.previewer = newFilePreviewer(self.vfs, self.services).Previewer.some

    let finder = newFinder(newStaticDataSource(res), filterAndSort=true)
    builder.finder = finder.some

    builder.handleItemConfirmed = proc(popup: ISelectorPopup, item: FinderItem): bool =
      self.openLocationFromFinderItem(item)
      true

    discard self.layout.pushSelectorPopup(builder)

proc gotoDefinitionAsync(self: TextDocumentEditor, popupSlot: string = ""): Future[void] {.async.} =
  let languageServer = self.document.getLanguageServer()
  if self.document.isNil:
    return

  if languageServer.getSome(ls):
    let locations = await ls.getDefinition(self.document.filename, self.selection.last)
    if self.document.isNil:
      return
    await self.gotoLocationAsync(locations, popupSlot)

proc gotoDeclarationAsync(self: TextDocumentEditor, popupSlot: string = ""): Future[void] {.async.} =
  let languageServer = self.document.getLanguageServer()
  if self.document.isNil:
    return

  if languageServer.getSome(ls):
    let locations = await ls.getDeclaration(self.document.filename, self.selection.last)
    if self.document.isNil:
      return
    await self.gotoLocationAsync(locations, popupSlot)

proc gotoTypeDefinitionAsync(self: TextDocumentEditor, popupSlot: string = ""): Future[void] {.async.} =
  let languageServer = self.document.getLanguageServer()
  if self.document.isNil:
    return

  if languageServer.getSome(ls):
    let locations = await ls.getTypeDefinition(self.document.filename, self.selection.last)
    if self.document.isNil:
      return
    await self.gotoLocationAsync(locations, popupSlot)

proc gotoImplementationAsync(self: TextDocumentEditor, popupSlot: string = ""): Future[void] {.async.} =
  let languageServer = self.document.getLanguageServer()
  if self.document.isNil:
    return

  if languageServer.getSome(ls):
    let locations = await ls.getImplementation(self.document.filename, self.selection.last)
    if self.document.isNil:
      return
    await self.gotoLocationAsync(locations, popupSlot)

proc gotoReferencesAsync(self: TextDocumentEditor, popupSlot: string = ""): Future[void] {.async.} =
  let languageServer = self.document.getLanguageServer()
  if self.document.isNil:
    return

  if languageServer.getSome(ls):
    let locations = await ls.getReferences(self.document.filename, self.selection.last)
    if self.document.isNil:
      return
    await self.gotoLocationAsync(locations, popupSlot)

proc switchSourceHeaderAsync(self: TextDocumentEditor): Future[void] {.async.} =
  let languageServer = self.document.getLanguageServer()
  if self.document.isNil:
    return

  if languageServer.getSome(ls):
    let filename = await ls.switchSourceHeader(self.document.filename)
    if self.document.isNil:
      return
    if filename.getSome(filename):
      discard self.layout.openFile(filename)

proc updateCompletionMatches(self: TextDocumentEditor, completionIndex: int): Future[seq[int]] {.async.} =
  let revision = self.completionEngine.revision

  await sleepAsync(0.milliseconds)
  if self.document.isNil or revision != self.completionEngine.revision:
    return

  while gAsyncFrameTimer.elapsed.ms > 5:
    await sleepAsync(0.milliseconds)
    if self.document.isNil or revision != self.completionEngine.revision:
      return

  if completionIndex notin 0..self.completionMatches.high:
    return newSeq[int]()

  let index = self.completionMatches[completionIndex].index
  let filterText = self.completions[index].filterText
  let label = self.completions[index].item.label

  var matches = newSeqOfCap[int](filterText.len)
  discard matchFuzzy(filterText, label, matches, true, defaultCompletionMatchingConfig)

  self.completionMatchPositions[index] = matches
  if self.showCompletions:
    self.markDirty()

  return matches

proc getCompletionMatches*(self: TextDocumentEditor, completionIndex: int): seq[int] =
  self.updateCompletionsFromEngine()

  if completionIndex in self.completionMatchPositions:
    return self.completionMatchPositions[completionIndex]

  if completionIndex in self.completionMatchPositionsFutures:
    let f = self.completionMatchPositionsFutures[completionIndex]
    if f.finished:
      return f.readFinished
    else:
      return @[]

  if completionIndex < self.completionMatches.len:
    self.completionMatchPositionsFutures[completionIndex] = self.updateCompletionMatches(completionIndex)

  return @[]

proc updateCompletionsFromEngine(self: TextDocumentEditor) =
  if not self.completionsDirty:
    return

  self.completions = self.completionEngine.getCompletions()
  self.completionMatches.setLen self.completions.len
  for i in 0..<self.completionMatches.len:
    self.completionMatches[i] = (i, 0)
  self.completionMatchPositions.clear()
  self.completionMatchPositionsFutures.clear()

  self.selectedCompletion = 0
  self.scrollToCompletion = self.selectedCompletion.some
  self.completionsDirty = false

proc showCompletionWindow(self: TextDocumentEditor) =
  self.showCompletions = true
  self.markDirty()

proc openLineSelectorPopup(self: TextDocumentEditor, minScore: float, sort: bool, slot: string) =
  var builder = SelectorPopupBuilder()
  builder.scope = "lines".some
  builder.scaleX = 1
  builder.scaleY = 0.8
  builder.maxDisplayNameWidth = 90
  builder.maxDisplayNameWidth = 100
  builder.slot = slot

  # todo: use RopeCursor?
  var res = newSeq[FinderItem]()
  for i in 0..<self.document.numLines:
    let line = self.document.getLine(i)
    if not line.isEmptyOrWhitespace:
      res.add FinderItem(
        displayName: $line,
        data: encodeFileLocationForFinderItem(self.document.filename, (i, 0).some),
      )

  builder.previewer = newFilePreviewer(self.vfs, self.services).Previewer.some
  let finder = newFinder(newStaticDataSource(res), filterAndSort=true, minScore=minScore, sort=sort)
  builder.finder = finder.some

  builder.handleItemConfirmed = proc(popup: ISelectorPopup, item: FinderItem): bool =
    self.openLocationFromFinderItem(item)
    true

  discard self.layout.pushSelectorPopup(builder)

proc openSymbolSelectorPopup(self: TextDocumentEditor, symbols: seq[Symbol], navigateOnSelect: bool, detailFilename: bool = false, slot: string = "") =
  var builder = SelectorPopupBuilder()
  builder.scope = "text-lsp-locations".some
  builder.scaleX = 0.85
  builder.scaleY = 0.8
  builder.slot = slot

  var res = newSeq[FinderItem]()
  for i, symbol in symbols:
    var details = @[$symbol.symbolType]
    if detailFilename:
      details.add symbol.filename
    res.add FinderItem(
      displayName: symbol.name,
      details: details,
      data: encodeFileLocationForFinderItem(symbol.filename, symbol.location.some),
    )

  builder.previewer = newFilePreviewer(self.vfs, self.services).Previewer.some
  let finder = newFinder(newStaticDataSource(res), filterAndSort=true)
  builder.finder = finder.some

  builder.handleItemConfirmed = proc(popup: ISelectorPopup, item: FinderItem): bool =
    self.openLocationFromFinderItem(item)
    true

  discard self.layout.pushSelectorPopup(builder)

proc gotoSymbolAsync(self: TextDocumentEditor, popupSlot: string = ""): Future[void] {.async.} =
  let languageServer = self.document.getLanguageServer()
  if self.document.isNil:
    return

  if languageServer.getSome(ls):
    let symbols = await ls.getSymbols(self.document.filename)
    if self.document.isNil:
      return
    if symbols.len == 0:
      return

    self.openSymbolSelectorPopup(symbols, navigateOnSelect=true, slot=popupSlot)

type
  LspWorkspaceSymbolsDataSource* = ref object of DataSource
    workspace: Workspace
    languageServer: LanguageServer
    query: string
    delayedTask: DelayedTask
    filename: string

proc createFinderItem(workspace: Workspace, symbol: WorkspaceSymbol, path: string, loc: Cursor, hasLoc: bool): FinderItem =
  let relPath = workspace.getRelativePathSync(path).get(path)
  let (folder, name) = relPath.splitPath
  return FinderItem(
    displayName: symbol.name,
    details: @[$symbol.kind, name, folder],
    data: $ %*{
      "path": path,
      "line": loc.line,
      "column": loc.column,
      "symbol": symbol.toJson,
      "hasLoc": hasLoc,
    },
  )

proc getWorkspaceSymbolsLspWorkspaceSymbolsDataSource(self: LspWorkspaceSymbolsDataSource): Future[void] {.async.} =
  let symbols = self.languageServer.getWorkspaceSymbolsRaw(self.filename, self.query).await
  var t = startTimer()
  var items = newItemList(symbols.len)
  var index = 0
  for s in symbols:
    let loc = s.location.get((0, 0))

    items[index] = createFinderItem(self.workspace, s.symbol, s.path, loc, s.location.isSome)
    inc index

    if t.elapsed.ms > 5:
      try:
        await sleepAsync(0.milliseconds)
        t = startTimer()
      except:
        discard

  # debugf"[getWorkspaceSymbolsLspWorkspaceSymbolsDataSource] {t.elapsed.ms}ms"

  items.setLen(index)
  self.onItemsChanged.invoke items

proc lspWorkspaceSymbolsDataSourceClose(self: DataSource) =
  let self = self.LspWorkspaceSymbolsDataSource
  self.delayedTask.deinit()
  self.delayedTask = nil

proc lspWorkspaceSymbolsDataSourceSetQuery(self: DataSource, query: string) =
  let self = self.LspWorkspaceSymbolsDataSource
  self.query = query

  if self.delayedTask.isNil:
    asyncSpawn self.getWorkspaceSymbolsLspWorkspaceSymbolsDataSource()
    self.delayedTask = startDelayedPaused(500, repeat=false):
      asyncSpawn self.getWorkspaceSymbolsLspWorkspaceSymbolsDataSource()
  else:
    if self.languageServer.refetchWorkspaceSymbolsOnQueryChange:
      self.delayedTask.reschedule()

proc newLspWorkspaceSymbolsDataSource(languageServer: LanguageServer, workspace: Workspace, filename: string): LspWorkspaceSymbolsDataSource =

  new result
  result.languageServer = languageServer
  result.workspace = workspace
  result.filename = filename
  result.closeImpl = lspWorkspaceSymbolsDataSourceClose
  result.setQueryImpl = lspWorkspaceSymbolsDataSourceSetQuery

proc gotoWorkspaceSymbolAsync(self: TextDocumentEditor, query: string = "", slot: string = ""): Future[void] {.async.} =
  let languageServer = self.document.getLanguageServer()
  if self.document.isNil:
    return

  if languageServer.getSome(ls):
    var builder = SelectorPopupBuilder()
    builder.scope = "text-lsp-locations".some
    builder.scaleX = 0.85
    builder.scaleY = 0.8
    builder.slot = slot

    builder.previewer = newFilePreviewer(self.vfs, self.services).Previewer.some
    let finder = newFinder(newLspWorkspaceSymbolsDataSource(ls, self.workspace, self.getFileName()), filterAndSort=true)
    builder.finder = finder.some

    builder.handleItemConfirmed = proc(popup: ISelectorPopup, item: FinderItem): bool =
      try:
        let jsonData = item.data.parseJson
        if jsonData.hasKey("symbol"):
          var rawSymbol: WorkspaceSymbol = jsonData["symbol"].jsonTo(WorkspaceSymbol)
          if rawSymbol.location.asUriObject().isSome:
            asyncSpawn (proc(): Future[void] {.async.} =
              let resolved = await ls.resolveWorkspaceSymbol(rawSymbol)
              if resolved.getSome(d):
                self.openFileAt(d.filename, d.location.toSelection.some)
              else:
                self.openLocationFromFinderItem(item)
            )()
            return true
      except:
        discard
      self.openLocationFromFinderItem(item)
      true

    var selectionVersion = 0
    builder.handleItemSelected = proc(popup: ISelectorPopup, item: FinderItem) =
      try:
        inc selectionVersion
        let jsonData = item.data.parseJson
        if jsonData.hasKey("symbol") and not jsonData["hasLoc"].jsonTo(bool):
          var rawSymbol: WorkspaceSymbol = jsonData["symbol"].jsonTo(WorkspaceSymbol)
          if rawSymbol.location.asUriObject().isSome:
            let version = selectionVersion
            asyncSpawn (proc(): Future[void] {.async.} =
              let resolved = await ls.resolveWorkspaceSymbol(rawSymbol)
              if version != selectionVersion:
                return
              if resolved.getSome(d):
                let item = createFinderItem(self.workspace, rawSymbol, d.filename, d.location, hasLoc = true)
                popup.preview(item)
            )()
      except:
        discard

    discard self.layout.pushSelectorPopup(builder)

proc gotoDefinition*(self: TextDocumentEditor, popupSlot: string = "") =
  asyncSpawn self.gotoDefinitionAsync(popupSlot)

proc gotoDeclaration*(self: TextDocumentEditor, popupSlot: string = "") =
  asyncSpawn self.gotoDeclarationAsync(popupSlot)

proc gotoTypeDefinition*(self: TextDocumentEditor, popupSlot: string = "") =
  asyncSpawn self.gotoTypeDefinitionAsync(popupSlot)

proc gotoImplementation*(self: TextDocumentEditor, popupSlot: string = "") =
  asyncSpawn self.gotoImplementationAsync(popupSlot)

proc gotoReferences*(self: TextDocumentEditor, popupSlot: string = "") =
  asyncSpawn self.gotoReferencesAsync(popupSlot)

proc switchSourceHeader*(self: TextDocumentEditor) =
  asyncSpawn self.switchSourceHeaderAsync()

proc getCompletions*(self: TextDocumentEditor) =
  if self.completionEngine.isNotNil:
    self.completionEngine.setCurrentLocations(self.selections)
    self.completionEngine.updateCompletions()
    self.lastCompletionTrigger = (self.document.buffer.version, self.selections[^1].last)
  self.completionsDirty = true
  self.showCompletionWindow()

proc gotoSymbol*(self: TextDocumentEditor, popupSlot: string = "") =
  asyncSpawn self.gotoSymbolAsync(popupSlot)

proc fuzzySearchLines*(self: TextDocumentEditor, minScore: float = 0.2, sort: bool = true, popupSlot: string = "") =
  self.openLineSelectorPopup(minScore, sort, popupSlot)

proc gotoWorkspaceSymbol*(self: TextDocumentEditor, query: string = "", popupSlot: string = "") =
  asyncSpawn self.gotoWorkspaceSymbolAsync(query, popupSlot)

proc renameAsync(self: TextDocumentEditor) {.async.} =
  let languageServer = self.document.getLanguageServer()
  if self.document.isNil:
    return

  if languageServer.isNone:
    log lvlError, &"Can't rename, no language server"
    return

  let commandLineEditor = self.editors.commandLineEditor.TextDocumentEditor
  if commandLineEditor == self:
    return

  let s = self.getSelectionForMove(self.selection.last, "word")
  let text = self.document.contentString(s)

  getServiceChecked(CommandLineService).openCommandLine text, "new name: ", proc(newName: Option[string]): Option[string] =
    if newName.getSome(newName):
      let name = newName
      languageServer.get.rename(self.document.filename, self.selection.last, name).thenIt:
        if self.document.isNil:
          return

        if it.isSuccess and it.result.len > 0:
          log lvlInfo, &"Apply workspace edit for rename:\n{it.result[0]}"
          # todo: handle multiple workspace edits by allowing to choose one.
          asyncSpawn asyncDiscard applyWorkspaceEdit(self.editors, self.vfs, it.result[0])
        elif it.isError:
          log lvlError, &"Failed to rename to '{name}': {it.error}"

  commandLineEditor.config.setTextDisableCompletions(true)
  commandLineEditor.move("(file) (end)")

proc rename*(self: TextDocumentEditor) =
  asyncSpawn self.renameAsync()

proc hideCompletions*(self: TextDocumentEditor) =
  # log lvlInfo, fmt"hideCompletions {self.document.filename}"
  self.showCompletions = false
  self.markDirty()

proc selectPrevCompletion*(self: TextDocumentEditor) =
  if self.completionMatches.len > 0:
    let len = self.completionMatches.len
    self.selectedCompletion = (self.selectedCompletion - 1 + len) mod len
  else:
    self.selectedCompletion = 0
  self.scrollToCompletion = self.selectedCompletion.some
  self.markDirty()

proc selectNextCompletion*(self: TextDocumentEditor) =
  if self.completionMatches.len > 0:
    self.selectedCompletion = (self.selectedCompletion + 1) mod self.completionMatches.len
  else:
    self.selectedCompletion = 0
  self.scrollToCompletion = self.selectedCompletion.some
  self.markDirty()

proc selectPrevCompletionVisual*(self: TextDocumentEditor) =
  if self.completionsDrawnInReverse:
    self.selectNextCompletion()
  else:
    self.selectPrevCompletion()

proc selectNextCompletionVisual*(self: TextDocumentEditor) =
  if self.completionsDrawnInReverse:
    self.selectPrevCompletion()
  else:
    self.selectNextCompletion()

proc hasTabStops*(self: TextDocumentEditor): bool =
  return self.snippetComponent.currentSnippetData.isSome

proc clearTabStops*(self: TextDocumentEditor) =
  self.snippetComponent.currentSnippetData = SnippetData.none

proc applyAutoIndent(self: TextDocumentEditor, edits: var seq[Selection], texts: var seq[string]) =
  while texts.len < edits.len:
    texts.add texts[^1]

  for i, selection in edits:
    if texts[i].find('\n') == -1:
      continue

    var indentClosing = false
    if selection.first.column > 0:
      let runeLeft = self.document.runeAt (selection.first.line, selection.first.column - 1)
      let runeRight = self.document.runeAt selection.last

      if runeLeft.getMatchingGroupChar() == runeRight:
        indentClosing = true

    let line = $self.document.getLine(selection.last.line)
    let indentStyle = self.document.getIndentStyle()
    let indentWidth = self.document.config.getTextTabWidth()
    let indentLevel = indentLevelForLine(line, indentWidth)
    let indent = indentForNewLine(self.document.config.getTextIndentAfter(), line, indentStyle, indentWidth, selection.last.column)

    let originalText = texts[i]
    texts[i].setLen(0)
    var k = 0
    for line in originalText.splitLines(keepEol = true):
      texts[i].add line

      if line.endsWith("\n"):
        # todo: don't use getLine
        if indent.len > 0:
          texts[i].add indent

    if indentClosing:
      texts[i].add "\n"
      texts[i].add getIndentString(indentStyle, indentWidth).repeat(indentLevel)

      inc k

proc joinSnippetBody(body: JsonNode): string {.raises: [ValueError].} =
  if body.kind != JArray:
    raise newException(ValueError, "Invalid snippet body, expected array, got " & $body.kind)
  var text = ""
  for i, line in body.elems:
    if text.len > 0:
      text.add "\n"
    text.add line.getStr
  return text

proc createCompletionFromSnippet*(self: TextDocumentEditor, snippet: JsonNode): Completion =
  try:
    let prefix = if snippet.kind == JObject and snippet.hasKey("prefix"): snippet["prefix"].getStr else: "temp"
    let text = if snippet.kind == JObject and snippet.hasKey("body"):
      joinSnippetBody(snippet["body"])
    elif snippet.kind == JArray:
      joinSnippetBody(snippet)
    elif snippet.kind == JString:
      snippet.getStr
    else:
      raise newException(ValueError, "Invalid json type for snippet: " & $snippet.kind)

    let edit = LspTextEdit(
      `range`: language_server.Range(
        start: Position(line: -1, character: -1),
        `end`: Position(line: -1, character: -1),
      ),
      newText: text,
    )
    return Completion(
      item: CompletionItem(
        kind: CompletionKind.Snippet,
        label: prefix,
        detail: prefix.some,
        insertTextFormat: InsertTextFormat.Snippet.some,
        textEdit: init(CompletionItemTextEditVariant, edit).some,
      ),
    )
  except CatchableError as e:
    log lvlError, &"Failed to create completion from snippet: {e.msg}"

proc applyCompletion*(self: TextDocumentEditor, completion: Completion) =
  if self.document.readOnly:
    return
  let completion = completion
  log(lvlInfo, fmt"Applying completion {completion.item.label}")

  let insertTextFormat = completion.item.insertTextFormat.get(InsertTextFormat.PlainText)

  var cursorEditSelections: seq[Selection] = @[]
  var cursorInsertTexts: seq[string] = @[]
  var editSelection: Selection

  let cursor = self.selection.last
  let cursorColumnIndex = self.document.rope.runeIndexInLine(cursor)
  let offset: tuple[lines: int, columns: RuneCount] = if completion.origin.getSome(origin):
    (cursor.line - origin.line, cursorColumnIndex - origin.column)
  else:
    (0, 0.RuneCount)

  if completion.item.textEdit.getSome(edit):
    if edit.asLspTextEdit().getSome(edit):
      if edit.`range`.start.line < 0:
        editSelection = self.document.getCompletionSelectionAt(cursor)
      else:
        let r = edit.`range`
        let runeSelection = (
          (r.start.line + offset.lines, r.start.character.RuneIndex + offset.columns),
          (r.`end`.line + offset.lines, r.`end`.character.RuneIndex + offset.columns),
        )
        let selection = self.document.runeSelectionToSelection(runeSelection)

        editSelection = selection
        editSelection.last = cursor

      for i, s in self.selections:
        if i < self.selections.high:
          cursorEditSelections.add self.document.getCompletionSelectionAt(s.last)
          cursorInsertTexts.add edit.newText

      cursorEditSelections.add editSelection
      cursorInsertTexts.add edit.newText

    elif edit.asInsertReplaceEdit().isSome:
      return

    else:
      return

  else:
    let insertText = completion.item.insertText.get(completion.item.label)
    for i in 0..self.selections.high:
      cursorInsertTexts.add insertText
    cursorEditSelections = self.selections.mapIt(self.document.getCompletionSelectionAt(it.last))
    editSelection = cursorEditSelections[^1]

  editSelection = cursorEditSelections[^1]

  var snippetData = SnippetData.none
  if insertTextFormat == InsertTextFormat.Snippet:
    let insertText = cursorInsertTexts[^1]
    let snippet = parseSnippet(insertText)
    if snippet.isSome:
      let filenameParts = self.document.filename.splitFile
      let variables = toTable {
        "TM_FILENAME": filenameParts.name & filenameParts.ext,
        "TM_FILENAME_BASE": filenameParts.name,
        "TM_FILETPATH": self.document.localizedPath,
        "TM_DIRECTORY": filenameParts.dir,
        "TM_LINE_INDEX": $editSelection.last.line,
        "TM_LINE_NUMBER": $(editSelection.last.line + 1),
        "TM_CURRENT_LINE": $self.document.getLine(editSelection.last.line),
        "TM_CURRENT_WORD": "todo",
        "TM_SELECTED_TEXT": self.document.contentString(self.selection),
      }

      let indents = cursorEditSelections.mapIt(self.document.rope.indentBytes(it.first.line))
      try:
        var data = snippet.get.createSnippetData(cursorEditSelections, variables, indents)
        let indent = self.document.getIndentString()
        for i, insertText in cursorInsertTexts.mpairs:
          let indentLevel = self.document.getIndentLevelForLine(cursorEditSelections[i].first.line, self.document.tabWidth())
          insertText = data.text.indentExtraLines(indentLevel, indent)
        snippetData = data.some
      except CatchableError:
        discard

  var editSelections: seq[Selection] = @[]
  var insertTexts: seq[string] = @[]

  editSelections.add cursorEditSelections
  insertTexts.add cursorInsertTexts

  # Create anchors for additional edits before applying the completion so we can later apply the additional
  # edits at the correct location
  var additionalEditSelections = newSeq[Selection]()
  for edit in completion.item.additionalTextEdits:
    let runeSelection = (
      (edit.`range`.start.line, edit.`range`.start.character.RuneIndex),
      (edit.`range`.`end`.line, edit.`range`.`end`.character.RuneIndex),
    )
    let selection = self.document.runeSelectionToSelection(runeSelection)
    additionalEditSelections.add selection
  var additionalEditAnchors = self.createAnchors(additionalEditSelections)

  # Apply auto indenting to non-snippet completions
  if snippetData.isNone:
    self.applyAutoIndent(editSelections, insertTexts)

  let newSelections = self.document.edit(editSelections, self.selections, insertTexts)
  self.selections = newSelections.mapIt(it.last.toSelection)

  if snippetData.isSome:
    for key, tabstops in snippetData.get.tabStops:
      snippetData.get.tabStopAnchors[key] = self.createAnchors(tabstops)

  for i, edit in completion.item.additionalTextEdits:
    editSelections = self.resolveAnchors(@[additionalEditAnchors[i]])
    insertTexts = @[completion.item.additionalTextEdits[i].newText]
    discard self.document.edit(editSelections, self.selections, insertTexts)

  if snippetData.isSome:
    self.snippetComponent.currentSnippetData = snippetData
    self.move("(next-tab-stop)")

  if completion.item.showCompletionsAgain.get(false):
    self.autoShowCompletions()

proc applyCompletion*(self: TextDocumentEditor, completion: JsonNode) =
  try:
    let completion = completion.jsonTo(Completion)
    self.applyCompletion(completion)
  except CatchableError as e:
    log lvlError, &"[applyCompletion] Failed to parse completion {completion.pretty}: {e.msg}"

proc isShowingCompletions*(self: TextDocumentEditor): bool =
  return self.showCompletions and self.completions.len > 0

proc applySelectedCompletion*(self: TextDocumentEditor) =
  if not self.showCompletions:
    return

  if self.selectedCompletion > self.completionMatches.high:
    return

  let cursor = self.selection.last
  let runeCursor = (cursor.line, self.document.rope.runeIndexInLine(cursor))
  var completion = self.completions[self.completionMatches[self.selectedCompletion].index]

  self.addNextCheckpoint("insert")
  self.applyCompletion(completion)

  # apply-selected-completion commands are not recorded, instead the specific selected completion is so that
  # repeating always inserts what was completed when recording.
  if self.commandComponent.bIsRecordingCurrentCommand:
    completion.origin = runeCursor.some
    self.registers.recordCommand(".apply-completion " & $completion.toJson)

proc showSignatureHelpAsync(self: TextDocumentEditor, cursor: Cursor, hideIfEmpty: bool): Future[void] {.async.} =
  if not self.config.getTextSignatureHelpEnabled():
    return

  let languageServer = self.document.getLanguageServer()
  if languageServer.isNone:
    return

  let signatureHelps = await languageServer.get.getSignatureHelp(self.document.filename, cursor)
  if self.document.isNil:
    return

  if self.selection.last.line != cursor.line:
    return

  if signatureHelps.isSuccess:
    var numSignatures = 0
    for res in signatureHelps.result:
      numSignatures += res.signatures.len

    if numSignatures == 0:
      # If we don't find signatures, check if we're still in the parameter list of the last successful signature help,
      # and reuse that if so.
      let move = self.config.getTextSignatureHelpMove()
      let argListRanges = self.getSelectionsForMove(@[cursor.toSelection], move)
      if argListRanges.len > 0 and self.signatureHelpLocation == argListRanges[0].first:
        # Argument list still starts at same place, so assume same argument list and show the previous.
        return

    self.showSignatureHelp = true
    self.signatures.setLen(0)
    var signatureIndex = 0
    var parameterIndex = 0
    for res in signatureHelps.result:
      if res.activeSignature.isSome:
        signatureIndex = res.activeSignature.get()

      if res.activeParameter.isSome:
        parameterIndex = res.activeParameter.get()

      for sig in res.signatures:
        self.signatures.add sig

    self.currentSignature = signatureIndex
    self.currentSignatureParam = parameterIndex

    if self.signatures.len == 0 and hideIfEmpty:
      self.showSignatureHelp = false

    else:
      self.hoverComponent.clearHoverView()
      self.hoverComponent.showHover = false
      self.signatureHelpLocation = cursor
      let move = self.config.getTextSignatureHelpMove()
      let argListRanges = self.getSelectionsForMove(@[cursor.toSelection], move)
      if argListRanges.len > 0:
        self.signatureHelpLocation = argListRanges[0].first

  else:
    self.showSignatureHelp = false
    log lvlError, $signatureHelps

  self.markDirty()

proc showSignatureHelp*(self: TextDocumentEditor) =
  ## Shows lsp signature information for the current selection.
  ## Does nothing if no language server is available or the language server doesn't return any info.
  asyncSpawn self.showSignatureHelpAsync(self.selection.last, hideIfEmpty = false)

proc toggleSignatureHelp*(self: TextDocumentEditor) =
  ## Shows lsp signature information for the current selection.
  ## Does nothing if no language server is available or the language server doesn't return any info.
  if self.showSignatureHelp:
    self.showSignatureHelp = false
    self.markDirty()
  else:
    asyncSpawn self.showSignatureHelpAsync(self.selection.last, hideIfEmpty = false)

proc hideSignatureHelp*(self: TextDocumentEditor) =
  ## Hides the hover information.
  self.showSignatureHelp = false
  self.markDirty()

proc showSignatureHelpForDelayed*(self: TextDocumentEditor, cursor: Cursor) =
  ## Show signature information for the given cursor after a delay.
  let delayMs = self.config.getTextSignatureHelpDelay()
  if self.showSignatureHelpTask.isNil:
    self.showSignatureHelpTask = startDelayed(delayMs, repeat=false):
      asyncSpawn self.showSignatureHelpAsync(self.selection.last, hideIfEmpty = true)
  else:
    self.showSignatureHelpTask.interval = delayMs
    self.showSignatureHelpTask.schedule()

  self.markDirty()

proc getDiagnosticsWithNoCodeActionFetched(self: TextDocumentEditor, ls: LanguageServer): seq[LspDiagnostic] =
  let codeActions = self.codeActions.mgetOrPut(ls.name).addr
  let visibleRange = self.visibleTextRange(0)
  for diagnosticsData in self.document.diagnosticsPerLS.mitems:
    if ls != nil and diagnosticsData.languageServer != ls:
      continue

    for d in diagnosticsData.currentDiagnostics.mitems:
      if d.selection.first > visibleRange.last or d.selection.last < visibleRange.first:
        continue

      if codeActions[].contains(d.selection.first.line):
        continue
      codeActions[][d.selection.first.line] = @[]

      # todo: correctly convert selection coordinate (line, bytes) to lsp (line, rune?)
      result.add LspDiagnostic(
        range: language_server.Range(
          start: Position(line: d.selection.first.line, character: d.selection.first.column),
          `end`: Position(line: d.selection.last.line, character: d.selection.last.column),
        ),
        severity: d.severity,
        code: d.code,
        codeDescription: d.codeDescription,
        source: d.source,
        message: d.message,
        tags: d.tags,
        relatedInformation: d.relatedInformation,
        data: d.data,
      )

proc executeCommandOrCodeAction(self: TextDocumentEditor, commandOrAction: CodeActionOrCommand) {.async.} =
  if self.document.getLanguageServer().getSome(ls):
    if self.document.isNil:
      return

    case commandOrAction.kind:
    of CodeActionKind.Command:
      log lvlInfo, &"Run lsp command {commandOrAction.command}"
      let res = await ls.executeCommand(commandOrAction.command.command, commandOrAction.command.arguments)
      if res.isError:
        log lvlError, &"Failed to execute lsp command '{commandOrAction.command.command}, {commandOrAction.command.arguments}': {res.error}"

    of CodeActionKind.CodeAction:
      if commandOrAction.action.edit.getSome(edit):
        discard await applyWorkspaceEdit(self.editors, self.vfs, edit)
        if self.document.isNil:
          return

      if commandOrAction.action.command.getSome(command):
        log lvlInfo, &"Run lsp command {command}"
        let res = await ls.executeCommand(command.command, command.arguments)
        if res.isError:
          log lvlError, &"Failed to execute lsp command '{command.command}, {command.arguments}': {res.error}"

proc updateCodeActionAsync(self: TextDocumentEditor, ls: LanguageServer, selection: Selection, versionId: BufferVersionId,
    diagnosticsVersion: int, addSign: bool): Future[void] {.async.} =
  # todo: correctly convert selection coordinate (line, bytes) to lsp (line, rune?)
  let codeActions = self.codeActions.mgetOrPut(ls.name).addr
  let actions = await ls.getCodeActions(self.document.filename, selection, @[])
  let lastDiagnosticsVersion = self.lastDiagnosticsVersions.getOrDefault(ls.name, 0)
  if self.document == nil or self.document.buffer.versionId != versionId or lastDiagnosticsVersion != diagnosticsVersion:
    return
  if actions.kind == Success and actions.result.len > 0:
    if addSign:
      let sign = self.config.getTextCodeActionsSign()
      if sign.len > 0:
        let signWidth = self.config.getTextCodeActionsSignWidth()
        let color = self.config.getTextCodeActionsSignColor()
        discard self.decorations.addSign(idNone(), selection.first.line, sign, group = "code-actions-" & ls.name, color = color, width = signWidth)

    for actionOrCommand in actions.result:
      if actionOrCommand.asCommand().getSome(command):
        codeActions[].mgetOrPut(selection.first.line, @[]).add CodeActionOrCommand(kind: CodeActionKind.Command, command: command, selection: selection, languageServerName: ls.name)
      elif actionOrCommand.asCodeAction().getSome(codeAction):
        codeActions[].mgetOrPut(selection.first.line, @[]).add CodeActionOrCommand(kind: CodeActionKind.CodeAction, action: codeAction, selection: selection, languageServerName: ls.name)
      else:
        log lvlWarn, &"Failed to parse code action: {actionOrCommand}"

  self.markDirty()

proc selectCodeActionAsync(self: TextDocumentEditor) {.async.} =
  let line = self.selection.last.line
  var res = newSeq[FinderItem]()

  proc collectCodeActions() =
    for codeActions in self.codeActions.mvalues:
      if line notin codeActions:
        continue

      for i, commandOrAction in codeActions[line]:
        if commandOrAction.selection.first > self.selection.last or commandOrAction.selection.last < self.selection.last:
          continue

        case commandOrAction.kind:
        of CodeActionKind.Command:
          res.add FinderItem(
            displayName: commandOrAction.command.title,
            data: $commandOrAction.toJson,
          )
        of CodeActionKind.CodeAction:
          res.add FinderItem(
            displayName: commandOrAction.action.title,
            data: $commandOrAction.toJson,
          )

  collectCodeActions()

  if res.len == 0:
    if self.document.getLanguageServer().getSome(ls):
      let lastDiagnosticsVersion = self.lastDiagnosticsVersions.getOrDefault(ls.name, 0)
      await self.updateCodeActionAsync(ls, self.selection, self.document.buffer.versionId, lastDiagnosticsVersion, addSign = false)
    else:
      log lvlError, &"Can't select code actions: No language server attached."
      return

    collectCodeActions()

  if res.len == 0:
    return

  var builder = SelectorPopupBuilder()
  builder.scope = "code-actions".some
  builder.scaleX = 0.4
  builder.scaleY = 0.4

  let finder = newFinder(newStaticDataSource(res), filterAndSort=true)
  builder.finder = finder.some
  builder.handleItemConfirmed = proc(popup: ISelectorPopup, item: FinderItem): bool =
    try:
      let commandOrAction = item.data.parseJson.jsonTo(CodeActionOrCommand)
      asyncSpawn self.executeCommandOrCodeAction(commandOrAction)
    except:
      discard
    true

  discard self.layout.pushSelectorPopup(builder)

proc selectCodeAction*(self: TextDocumentEditor) =
  asyncSpawn self.selectCodeActionAsync()

proc updateCodeActionsAsync*(self: TextDocumentEditor, languageServer: Option[LanguageServer]): Future[void] {.async.} =
  if self.document.isNil:
    return

  if self.document.requiresLoad or self.document.isLoadingAsync:
    return

  let languageServers = if languageServer.getSome(ls):
    @[ls]
  else:
    self.document.languageServerList.languageServers

  for ls in languageServers:
    let versionId = self.document.buffer.versionId
    let diagnostics = self.getDiagnosticsWithNoCodeActionFetched(ls)
    if diagnostics.len == 0:
      return

    let diagnosticsVersion = self.lastDiagnosticsVersions.getOrDefault(ls.name, 0)

    for d in diagnostics:
      let selection: Selection = (
        (d.`range`.start.line, d.`range`.start.character),
        (d.`range`.`end`.line, d.`range`.`end`.character))
      asyncSpawn self.updateCodeActionAsync(ls, selection, versionId, diagnosticsVersion, addSign = true)

proc clearDiagnostics*(self: TextDocumentEditor) =
  self.document.clearDiagnostics()
  self.markDirty()

proc updateInlayHints*(self: TextDocumentEditor) =
  self.inlayHints.updateInlayHints()

proc updateCodeActions*(self: TextDocumentEditor) =
  if self.codeActionsTask.isNil:
    self.codeActionsTask = startDelayed(200, repeat=false):
      asyncSpawn self.updateCodeActionsAsync(LanguageServer.none)
  else:
    self.codeActionsTask.reschedule()

proc lspInfo*(self: TextDocumentEditor) =
  var builder = SelectorPopupBuilder()
  builder.scope = "lsp-info".some
  builder.scaleX = 0.4
  builder.scaleY = 0.4

  var res = newSeq[FinderItem]()
  for ls in self.document.languageServerList.languageServers:
    res.add FinderItem(
      displayName: ls.name,
    )

  let finder = newFinder(newStaticDataSource(res), filterAndSort=true)
  builder.finder = finder.some

  discard self.layout.pushSelectorPopup(builder)

proc setReadOnly*(self: TextDocumentEditor, readOnly: bool) =
  ## Sets the internal readOnly flag, but doesn't not change permissions of the underlying file
  self.document.setReadOnly(readOnly)
  self.markDirty()

proc setFileReadOnlyAsync*(self: TextDocumentEditor, readOnly: bool) {.async.} =
  ## Tries to set the underlying files write permissions
  if not self.document.setFileReadOnlyAsync(readOnly).await:
    log lvlError, fmt"Failed to change readOnly status of '{self.document.filename}'"
    return

  self.markDirty()

proc setFileReadOnly*(self: TextDocumentEditor, readOnly: bool) =
  asyncSpawn self.setFileReadOnlyAsync(readOnly)

proc getAvailableCursors*(self: TextDocumentEditor): seq[Cursor] =
  let wordRunes = self.document.config.getTextCompletionWordChars()
  let rope {.cursor.} = self.document.rope

  let max = self.config.getTextChooseCursorMax()
  for chunk in self.lastRenderedChunks:
    var startsWithWord = true
    if chunk.range.a.column > 0:
      let currentIsWord = rope.runeAt(chunk.range.a) in wordRunes
      let prevIsWord = rope.runeAt(rope.clipPoint(point(chunk.range.a.row, chunk.range.a.column - 1), Bias.Left)) in wordRunes
      if prevIsWord == currentIsWord:
        startsWithWord = false

    let str = self.document.contentString((chunk.range.a.toCursor, chunk.range.b.toCursor))
    var i = 0
    while i < str.len:
      while i < str.len and str[i] == ' ':
        inc i
        startsWithWord = true

      var endIndex = str.find(' ', i)
      if endIndex == -1:
        endIndex = str.len

      if startsWithWord and endIndex - i >= 2:
        result.add (chunk.range.a + point(0, i)).toCursor
        if result.len >= max:
          break

      i = endIndex
      startsWithWord = true

proc getCombinationsOfLength*(self: TextDocumentEditor, keys: openArray[string],
    disallowedPairs: HashSet[string], length: int, disallowDoubles: bool): seq[string] =
  if length <= 1:
    return @keys
  for key in keys:
    for next in self.getCombinationsOfLength(keys, disallowedPairs, length - 1, disallowDoubles):
      if (key & next[0]) in disallowedPairs or (next[0] & key) in disallowedPairs:
        continue
      if disallowDoubles and key == next[0..0]:
        continue

      result.add key & next

proc assignKeys*(self: TextDocumentEditor, cursors: openArray[Cursor]): seq[string] =
  let possibleKeys = ["r", "a", "n", "e", "t", "i", "g", "l", "f", "v", "d", "u", "o", "s"]
  let disallowedPairs = [
    "ao", "io", "rs", "ts", "iv", "al", "ec", "eo", "ns",
    "nh", "rg", "tf", "ui", "dt", "sd", "ou", "uv", "df"
  ].toHashSet
  for length in 2..4:
    if result.len == cursors.len:
      return
    for c in self.getCombinationsOfLength(possibleKeys, disallowedPairs, length, disallowDoubles=true):
      result.add c
      if result.len == cursors.len:
        return

proc getSelection*(self: TextDocumentEditor): Selection =
  self.selection

proc getSelections*(self: TextDocumentEditor): Selections =
  self.selections

proc setSelection*(self: TextDocumentEditor, selection: Selection, addToHistory: Option[bool] = bool.none) =
  self.`selections=`(@[selection], addToHistory)

proc setSelections*(self: TextDocumentEditor, selections: Selections, addToHistory: Option[bool] = bool.none) =
  if selections.len == 0:
    log lvlError, &"Failed to set selections for '{self.getFileName()}': no selections provided"
    return
  self.`selections=`(selections, addToHistory)

proc setTargetSelection*(self: TextDocumentEditor, selection: Selection) =
  self.targetSelection = selection

proc enterChooseCursorMode*(self: TextDocumentEditor, action: string) =
  const mode = "temp.choose-cursor"
  let cursors = self.getAvailableCursors()
  let keys = self.assignKeys(cursors)
  var config = self.events.getEventHandlerConfig(mode)

  let overlayId = self.displayMap.overlay.allocateId().getOr:
    return

  for i in 0..min(cursors.high, keys.high):
    config.addCommand("", keys[i] & "<SPACE>", action & " " & $cursors[i].toJson)

  var progress = ""

  proc updateStyledTextOverrides() =
    self.displayMap.overlay.clear(overlayId)
    try:

      var options: seq[Cursor] = @[]
      for i in 0..min(cursors.high, keys.high):
        if not keys[i].startsWith(progress):
          continue

        if progress.len > 0:
          self.displayMap.overlay.addOverlay(cursors[i].toPoint...point(cursors[i].line, cursors[i].column + progress.len), progress, overlayId, "string")

        let cursor = (line: cursors[i].line, column: cursors[i].column + progress.len)
        let text = keys[i][progress.len..^1]
        self.displayMap.overlay.addOverlay(cursor.toPoint...point(cursor.line, cursor.column + text.len), text, overlayId, "constant.numeric")

        options.add cursors[i]

      if options.len == 1:
        self.displayMap.overlay.clear(overlayId)
        self.displayMap.overlay.releaseId(overlayId)
        self.document.notifyTextChanged()
        self.markDirty()
        self.removeMode(mode)
        discard self.handleAction(action, ($options[0].toJson), record=false)
    except:
      discard

    self.document.notifyTextChanged()
    self.markDirty()

  updateStyledTextOverrides()

  config.addCommand("", "<ESCAPE>", "setMode \"\"")

  let weakSelf {.cursor.} = self

  self.eventHandlerOverrides[mode] = proc(config: EventHandlerConfig): EventHandler =
    assignEventHandler(result, config):
      onAction:
        weakSelf.displayMap.overlay.clear(overlayId)
        weakSelf.displayMap.overlay.releaseId(overlayId)
        weakSelf.document.notifyTextChanged()
        weakSelf.markDirty()
        weakSelf.removeMode(mode)
        if weakSelf.handleAction(action, arg, record=true).isSome:
          Handled
        else:
          Ignored

      onInput:
        Ignored

      onProgress:
        progress.add inputToString(input)
        updateStyledTextOverrides()

      onCanceled:
        weakSelf.displayMap.overlay.clear(overlayId)
        weakSelf.displayMap.overlay.releaseId(overlayId)
        weakSelf.removeMode(mode)

  self.cursorVisible = true
  if self.blinkCursorTask.isNotNil and self.active:
    self.blinkCursorTask.reschedule()

  self.setMode(mode)

  self.markDirty()

proc runControlClickCommand*(self: TextDocumentEditor) =
  let commandName = self.config.getTextControlClickCommand()
  let args = self.config.getTextControlClickCommandArgs()
  if commandName.len == 0:
    return
  discard self.runAction(commandName, args)

proc runSingleClickCommand*(self: TextDocumentEditor) =
  let commandName = self.config.getTextSingleClickCommand()
  let args = self.config.getTextSingleClickCommandArgs()
  if commandName.len == 0:
    return
  discard self.runAction(commandName, args)

proc runDoubleClickCommand*(self: TextDocumentEditor) =
  let commandName = self.config.getTextDoubleClickCommand()
  let args = self.config.getTextDoubleClickCommandArgs()
  if commandName.len == 0:
    return
  discard self.runAction(commandName, args)

proc runTripleClickCommand*(self: TextDocumentEditor) =
  let commandName = self.config.getTextTripleClickCommand()
  let args = self.config.getTextTripleClickCommandArgs()
  if commandName.len == 0:
    return
  discard self.runAction(commandName, args)

proc runDragCommand*(self: TextDocumentEditor) =
  if self.lastPressedMouseButton == MouseButton.Left:
    self.runSingleClickCommand()
  elif self.lastPressedMouseButton == MouseButton.DoubleClick:
    self.runDoubleClickCommand()
  elif self.lastPressedMouseButton == MouseButton.TripleClick:
    self.runTripleClickCommand()

proc getCurrentEventHandlers*(self: TextDocumentEditor): seq[string] =
  return self.config.getTextModes()

proc setCustomHeader*(self: TextDocumentEditor, text: string) =
  self.customHeader = text
  self.markDirty()

proc cycleCase*(self: TextDocumentEditor, selection: Selection, inclusiveEnd: bool = false): string =
  return self.document.contentString(selection, inclusiveEnd).cycleCase()

proc cycleSelectedCase*(self: TextDocumentEditor) =
  var newTexts = self.selections.mapIt(self.cycleCase(it, self.useInclusiveSelections))
  self.selections = self.document.edit(self.selections, self.selections, newTexts, inclusiveEnd=self.useInclusiveSelections)
  if self.useInclusiveSelections:
    self.selections = self.selections.mapIt((it.first, self.doMoveCursorColumn(it.last, -1, wrap = false)))
  self.updateTargetColumn()
  self.markDirty()

proc textEditorHandleAction(self: DocumentEditor, action: string, arg: string, record: bool): Option[JsonNode] =
  daTag(daTextEditorCommand)
  let self = self.TextDocumentEditor
  # debugf "handleAction '{action}', '{arg}', record = {record}"
  if self.commandComponent.isNil:
    return

  try:
    var doRecord = record
    if self.commands.dontRecord:
      doRecord = false

    let oldDontRecord = self.commands.dontRecord
    if record:
      self.commands.dontRecord = true
    defer:
      if self.commandComponent.isNotNil and record:
        self.commands.dontRecord = oldDontRecord

    let noRecordActions = [
      "apply-selected-completion",
      "applySelectedCompletion",
    ].toHashSet

    let oldIsRecordingCurrentCommand = self.commandComponent.bIsRecordingCurrentCommand
    if record:
      self.commandComponent.bIsRecordingCurrentCommand = doRecord

    defer:
      if self.commandComponent.isNotNil and record:
        self.commandComponent.bIsRecordingCurrentCommand = oldIsRecordingCurrentCommand

    defer:
      if self.commandComponent.isNotNil and record:
        if self.commandComponent.recordCurrentCommandRegisters.len > 0:
          self.registers.recordCommand("." & action & " " & arg, self.commandComponent.recordCurrentCommandRegisters)
        self.commandComponent.recordCurrentCommandRegisters.setLen(0)

    if doRecord and action notin noRecordActions:
      self.registers.recordCommand("." & action & " " & arg)

    if not action.startsWith("("): # Hacky, this should not be checked here. Lisp commands are handled through self.commands
      self.commandComponent.commands.withValue(action, cmd):
        return newJString(cmd.cb(cmd.handler, arg)).some

      var args = newJArray()
      for a in newStringStream(arg).parseJsonFragments():
        args.add a

    let res = self.commands.executeCommand(action & " " & arg, record = false, context = newJexInt(self.id.int64), namespace = "text")
    if res.isSome:
      return newJString(res.get).some
  except CatchableError:
    log(lvlError, fmt"handleCommand: '{action}', Failed to parse args: '{arg}'")
  return JsonNode.none

proc handleInput(self: TextDocumentEditor, input: string, record: bool): EventResponse =
  try:
    if record:
      self.registers.recordCommand(".insert-text " & $input.newJString)

    self.insertText(input)
  except:
    discard
  return Handled

proc handleFocusChanged*(self: TextDocumentEditor, focused: bool) =
  if focused:
    if self.active and self.blinkCursorTask.isNotNil:
      self.blinkCursorTask.reschedule()

proc handleLanguageServerAttached(self: TextDocumentEditor, document: TextDocument,
    languageServer: LanguageServer) =
  # log lvlInfo, fmt"[handleLanguageServerAttached] '{self.document.filename}'"
  if languageServer.capabilities.completionProvider.isSome:
    if self.config.get("text.completion.lsp.enable", true):
      self.completionEngine.addProvider newCompletionProviderLsp(document, languageServer)
        .withMergeStrategy(MergeStrategy(kind: TakeAll))
        .withPriority(2)

  self.inlayHints.updateInlayHints()

proc handleDiagnosticsChanged(self: TextDocumentEditor, document: TextDocument, languageServer: LanguageServer) =
  if document != self.document:
    return

  self.lastDiagnosticsVersions.mgetOrPut(languageServer.name).inc
  self.codeActions.mgetOrPut(languageServer.name).clear()
  self.decorations.clearSigns("code-actions-" & languageServer.name)
  asyncSpawn self.updateCodeActionsAsync(languageServer.some)

proc handleTextDocumentBufferChanged(self: TextDocumentEditor, document: TextDocument) =
  if document != self.document:
    return

  self.closeDiff()
  self.snapshot = self.document.buffer.snapshot.clone()
  self.displayMap.setBuffer(self.snapshot.clone())
  self.selections = self.selections
  self.cursorHistories.setLen(0)
  self.hideCompletions()
  self.onDocumentChanged.invoke((self.document.Document,))
  self.inlayHints.updateInlayHints()
  self.searchComponent.updateSearchResults()
  self.markDirty()

proc handleEdits(self: TextDocumentEditor, edits: openArray[tuple[old, new: Selection]]) =
  self.displayMap.edit(self.document.buffer.snapshot.clone(), edits)
  if self.config.getTextWrapLines():
    self.displayMap.wrapMap.update(self.displayMap.tabMap.snapshot.clone(), force = true)

proc parseOverlayColor(text: string, kind: ColorType): UiColor {.raises: [CatchableError].} =
  case kind
  of Hex:
    let hex = if text.startsWith("#"): text[1..^1] else: text
    if hex.len notin [6, 8] or hex.anyIt(it notin HexDigits):
      raise newException(ValueError, "Invalid hex color: " & text)
    let c = if hex.len == 8: parseHexAlpha(hex) else: parseHex(hex)
    return rgba(c.r, c.g, c.b, c.a)
  of Float1, Float255:
    let numbers = text.findAllBounds(0, re"(\d+(\.\d+)?)")
    if numbers.len < 3:
      raise newException(ValueError, "Color requires at least three components: " & text)
    let scale = if kind == Float255: 255.0 else: 1.0
    var channels = [0.0'f32, 0.0'f32, 0.0'f32, 1.0'f32]
    for i in 0..<min(numbers.len, 4):
      let bounds = numbers[i]
      channels[i] = (text[bounds.first.column..<bounds.last.column].parseFloat / scale).float32
      if channels[i] < 0 or channels[i] > 1:
        raise newException(ValueError, "Color component is out of range: " & text)
    return rgba(channels[0], channels[1], channels[2], channels[3])

proc formatOverlayColor(text: string, kind: ColorType, value: UiColor): string {.raises: [CatchableError].} =
  case kind
  of Hex:
    let prefix = if text.startsWith("#"): "#" else: ""
    let hex = text[prefix.len..^1]
    let c = color(value.r, value.g, value.b, value.a)
    var formatted = if hex.len == 8 or value.a < 1: c.toHexAlpha else: c.toHex
    if hex.anyIt(it in {'a'..'f'}) and not hex.anyIt(it in {'A'..'F'}):
      formatted = formatted.toLowerAscii()
    return prefix & formatted
  of Float1, Float255:
    let numbers = text.findAllBounds(0, re"(\d+(\.\d+)?)")
    let channels = [value.r, value.g, value.b, value.a]
    let scale = if kind == Float255: 255.0'f32 else: 1.0'f32
    var offset = 0
    for i in 0..<min(numbers.len, 4):
      let bounds = numbers[i]
      result.add text[offset..<bounds.first.column]
      let original = text[bounds.first.column..<bounds.last.column]
      let scaled = channels[i] * scale
      var component = if kind == Float255 and not original.contains('.'):
          $scaled.round.int
        else:
          formatFloat(scaled.float, ffDecimal, 6)
      component.trimZeros()
      result.add component
      offset = bounds.last.column
    result.add text[offset..^1]

proc commitEditedColor(self: TextDocumentEditor, builder: var UiBuilder) =
  let overlay = self.editedColorOverlay
  let value = self.editedColor
  self.editedColorOverlay = nil
  if overlay == nil or value == overlay.value:
    return
  builder.enqueueNextFrame(proc() {.gcsafe, raises: [].} =
    try:
      if self.document != overlay.document or self.document == nil:
        log lvlWarn, "Color edit cancelled because the document changed"
        return
      if self.document.readOnly:
        log lvlWarn, "Cannot edit color in a read-only document"
        return
      let snapshot = self.document.buffer.snapshot.clone()
      let first = overlay.first.summaryOpt(Point, snapshot, resolveDeleted = false)
      let last = overlay.last.summaryOpt(Point, snapshot, resolveDeleted = false)
      if first.isNone or last.isNone or first.get > last.get:
        log lvlWarn, "Color edit cancelled because its range no longer exists"
        return
      let selection = (first.get...last.get).toSelection
      if self.document.contentString(selection) != overlay.original:
        log lvlWarn, "Color edit cancelled because its text changed"
        return
      let replacement = formatOverlayColor(overlay.original, overlay.kind, value)
      if replacement != overlay.original:
        self.document.addNextCheckpoint("color-picker")
        discard self.edit(@[selection], @[replacement])
        discard self.document.buffer.endTransaction()
    except CatchableError as e:
      log lvlError, "Failed to edit color: ", e.msg)

proc closeColorPicker*(self: TextDocumentEditor, builder: var UiBuilder) =
  if self.colorPickerStorage != nil:
    self.colorPickerStorage.open = false
    self.colorPickerStorage.openPrev = false
  self.commitEditedColor(builder)

proc renderColorOverlay(self: TextDocumentEditor, overlay: ColorOverlay,
    builder: var UiBuilder): Vec2 =
  if self.colorPickerStorage == nil:
    self.colorPickerStorage = ColorPickerStorage()
  let storage = self.colorPickerStorage
  let wasActive = self.editedColorOverlay == overlay
  var value = if wasActive: self.editedColor else: overlay.value
  let pickerIndex = builder.frame.nodes.len
  let changed = builder.colorPicker(value, storage)
  if builder.wasPressed(pickerIndex, includeChildren = true):
    self.colorPickerPressedFrame = builder.frameCtx.input.frameIndex
  let ownsPicker = storage.ownerId == builder.frame.nodes[pickerIndex].id
  if not wasActive and ownsPicker and storage.open:
    if self.editedColorOverlay != nil:
      self.commitEditedColor(builder)
    self.editedColorOverlay = overlay
    self.editedColor = if changed: value else: overlay.value
  elif wasActive:
    if changed:
      self.editedColor = value
    if not storage.open or not ownsPicker:
      self.commitEditedColor(builder)
  return vec2(builder.frame.nodes[pickerIndex].size.x,
    builder.frame.nodes[pickerIndex].size.y)

proc updateColorOverlays(self: TextDocumentEditor) {.async.} =
  if self.document == nil:
    return
  inc self.colorOverlayRequest
  let request = self.colorOverlayRequest
  if not self.config.getTextColorHighlightEnable():
    if self.overlayIdColorHighlight.isSome:
      self.displayMap.overlay.clear(self.overlayIdColorHighlight.get)
      self.displayMap.overlay.releaseId(self.overlayIdColorHighlight.get)
      self.overlayIdColorHighlight = int.none
    for overlay in self.colorOverlays:
      self.decorations.removeCustomRenderer(overlay.rendererId)
    self.colorOverlays.setLen(0)
    self.editedColorOverlay = nil
    if self.colorPickerStorage != nil:
      self.colorPickerStorage.open = false
      self.colorPickerStorage.openPrev = false
    return

  if self.overlayIdColorHighlight.isNone:
    self.overlayIdColorHighlight = self.displayMap.overlay.allocateId()
    if self.overlayIdColorHighlight.isNone:
      return

  let regex = self.config.getTextColorHighlightRegex().decodeRegex()
  let kind = self.config.getTextColorHighlightKind()
  try:
    let document = self.document
    let revision = document.revision
    let snapshot = document.buffer.snapshot.clone()
    let rope = snapshot.visibleText.clone()
    let colorRanges = await findAllAsync(rope.slice(int), regex)
    if self.document != document or self.colorOverlayRequest != request or
        document.revision != revision:
      return

    var overlays: seq[overlay_map.OverlayDef] = @[]
    var colorOverlays: seq[ColorOverlay]
    var retainedRenderers: HashSet[uint64] = initHashSet[uint64]()
    var previousByRange: Table[(Point, Point), ColorOverlay] = initTable[(Point, Point), ColorOverlay]()
    for previous in self.colorOverlays:
      if previous.document != document:
        continue
      let first = previous.first.summaryOpt(Point, snapshot, resolveDeleted = false)
      let last = previous.last.summaryOpt(Point, snapshot, resolveDeleted = false)
      if first.isSome and last.isSome:
        previousByRange[(first.get, last.get)] = previous
    for r in colorRanges:
      let text = $rope[r]
      var value: UiColor
      try:
        value = parseOverlayColor(text, kind)
      except CatchableError as e:
        log lvlWarn, "Invalid color overlay: ", e.msg
        continue
      var entry = previousByRange.getOrDefault((r.a, r.b))
      if entry != nil and (entry.original != text or entry.kind != kind):
        entry = nil
      if entry == nil:
        entry = ColorOverlay(document: document, original: text, kind: kind,
          value: value, first: snapshot.anchorAfter(r.a), last: snapshot.anchorBefore(r.b))
        capture entry:
          entry.rendererId = self.decorations.addCustomRenderer(
            proc(id: int64, size: Vec2, localOffset: int, builder: var UiBuilder): Vec2 =
              if localOffset != 0:
                return vec2(0, size.y)
              return self.renderColorOverlay(entry, builder))
      colorOverlays.add entry
      retainedRenderers.incl entry.rendererId.uint64
      overlays.add (r.a...r.a, " ", "", Bias.Left,
        entry.rendererId.int64, overlay_map.OverlayRenderLocation.Inline)

    if self.overlayIdColorHighlight.isSome:
      self.displayMap.overlay.addOverlays(self.overlayIdColorHighlight.get, true, overlays)
    for previous in self.colorOverlays:
      if previous.rendererId.uint64 notin retainedRenderers:
        self.decorations.removeCustomRenderer(previous.rendererId)
        if self.editedColorOverlay == previous:
          self.editedColorOverlay = nil
          self.colorPickerStorage.open = false
          self.colorPickerStorage.openPrev = false
    self.colorOverlays = colorOverlays

  except CatchableError as e:
    log lvlError, &"Failed to find colors: {e.msg}"

proc handleTextDocumentTextChanged(self: TextDocumentEditor) =
  let oldSnapshot = self.snapshot.move
  self.snapshot = self.document.buffer.snapshot.clone()

  if self.config.getTextScrollToEndOnInsert() and self.selections.len == 1 and self.selection == oldSnapshot.visibleText.summary.lines.toCursor.toSelection:
    self.selection = self.document.lastCursor.toSelection
    self.scrollToCursor()

  elif self.snapshot.replicaId == oldSnapshot.replicaId and self.snapshot.ownVersion >= oldSnapshot.ownVersion:
    let temp = self.selectionAnchors.mapIt (it[0].summaryOpt(Point, self.snapshot), it[1].summaryOpt(Point, self.snapshot))
    if temp.allIt(it[0].isSome and it[1].isSome):
      let newSelections = temp.mapIt (it[0].get, it[1].get).toSelection

      if newSelections.len > 0:
        # Selections are only carried along with the edit, which must not
        # scroll the view (e.g. on external reloads).
        self.withoutScrollRequest:
          self.selections = newSelections
    else:
      log lvlWarn, &"Invalid anchors: {self.selectionAnchors} -> {temp}"
      self.selectionAnchors = @[]

  self.withoutScrollRequest:
    self.clampSelection()
  self.searchComponent.updateSearchResults()
  self.inlayHints.updateInlayHints()
  asyncSpawn self.updateDiffLinesAsync()
  asyncSpawn self.updateColorOverlays()

  self.markDirty()

proc handleTextDocumentPreLoaded(self: TextDocumentEditor) =
  if self.document.isNil:
    return

  self.selectionsBeforeReload = self.selections
  self.wasAtEndBeforeReload = self.selectionsBeforeReload.len == 1 and self.selectionsBeforeReload[0] == self.document.lastCursor.toSelection

proc handleTextDocumentLoaded(self: TextDocumentEditor, changes: seq[Selection]) =
  if self.document.isNil:
    return

  # debugf"DocumentLoaded {self.id}, {self.usage}, '{self.document.filename}': targetSelections: {self.textEditorComponent.targetSelections}"

  if self.textEditorComponent.targetSelections.getSome(s):
    self.textEditorComponent.selections = s
    self.centerCursor(snap=true)

  elif self.config.get("text.scroll-to-change-on-reload", ScrollToChangeOnReload.none).getSome(scrollToChangeOnReload):
    case scrollToChangeOnReload
    of ScrollToChangeOnReload.First:
      if changes.len > 0:
        self.selection = changes[0].first.toSelection
        self.scrollToCursor()
    of ScrollToChangeOnReload.Last:
      if changes.len > 0 and self.wasAtEndBeforeReload:
        self.selection = changes[^1].last.toSelection
        self.scrollToCursor()

  elif self.selectionsBeforeReload.len > 0:
    # Diff based reloads move the selections through anchors in
    # handleTextDocumentTextChanged. Only a full replacement loses them, so
    # restore the old positions then. The viewport is kept stable by the scroll
    # anchor, so don't scroll to the cursor here.
    let fullReplace = changes.len == 1 and changes[0].first == (0, 0) and
      changes[0].last == self.document.lastCursor
    if fullReplace:
      self.withoutScrollRequest:
        self.selections = self.selectionsBeforeReload

  self.cursorHistories.setLen(0)
  self.textEditorComponent.clearTargetSelections()
  self.updateTargetColumn(Last)

  if self.diffDocument.isNotNil:
    asyncSpawn self.updateDiffAsync(gotoFirstDiff=false)

  self.eventBus.emit(&"editor/{self.id}/loaded", $self.id)

proc handleTextDocumentSaved(self: TextDocumentEditor) =
  log lvlInfo, fmt"handleTextDocumentSaved '{self.document.filename}'"
  if self.diffDocument.isNotNil:
    asyncSpawn self.updateDiffAsync(gotoFirstDiff=false)
  self.eventBus.emit(&"editor/{self.id}/saved", $self.id)
  self.markDirty()

proc handleCompletionsUpdated(self: TextDocumentEditor) =
  self.completionsDirty = true
  self.markDirty()

proc handleWrapMapUpdated(self: TextDocumentEditor, wrapMap: WrapMap, old: WrapMapSnapshot) =
  # Scroll stability is handled by the content scroll anchor at render time
  # (see widget_builder_text_document.restoreScrollAnchorNui).
  if self.document.isNil:
    return

  self.markDirty()

  if self.diffDocument.isNil:
    return

  if wrapMap == self.displayMap.wrapMap:
    self.diffDisplayMap.diffMap.update(self.diffChanges, self.displayMap.wrapMap.snapshot, reverse = false)
  elif wrapMap == self.diffDisplayMap.wrapMap:
    self.displayMap.diffMap.update(self.diffChanges, self.diffDisplayMap.wrapMap.snapshot, reverse = true)

proc handleDisplayMapUpdated(self: TextDocumentEditor, displayMap: DisplayMap, old: DisplayMapSnapshot) =
  if self.document.isNil:
    return

  if self.lastContentBounds.w == 0 or self.lastContentBounds.h == 0:
    return

  if displayMap == self.displayMap:
    self.markDirty()
  elif displayMap == self.diffDisplayMap:
    self.markDirty()

## Only use this to create TextDocumentEditorInstances
proc createTextEditorInstance(): TextDocumentEditor =
  let editor = TextDocumentEditor()
  editor.cursorsId = newId()
  editor.completionsId = newId()
  editor.signatureHelpId = newId()
  editor.init()
  {.gcsafe.}:
    allTextEditors.add editor
  return editor

import widget_builder_text_document

proc newTextEditor*(document: TextDocument, services: Services, initialSettings: JsonNodeEx): TextDocumentEditor =
  var self = createTextEditorInstance()
  self.namespace = "editor.text"
  self.services = services
  self.platform = self.services.getServiceChecked(PlatformService).platform
  self.configService = services.getServiceChecked(ConfigService)
  self.editors = services.getServiceChecked(DocumentEditorService)
  self.layout = services.getServiceChecked(LayoutService)
  self.vcs = self.services.getServiceChecked(VCSService)
  self.events = self.services.getServiceChecked(EventHandlerService)
  self.registers = self.services.getServiceChecked(Registers)
  self.workspace = self.services.getServiceChecked(Workspace)
  self.moveDatabase = self.services.getServiceChecked(MoveDatabase)
  self.eventBus = self.services.getServiceChecked(EventService)
  self.vfs = self.services.getServiceChecked(VFSService).vfs
  self.commands = self.services.getServiceChecked(CommandService)
  self.displayMap = DisplayMap.new()
  self.getStateImpl = textEditorGetStateJson
  self.restoreStateImpl = textEditorRestoreStateJson
  self.deinitImpl = textEditorDeinit
  self.handleActionImpl = textEditorHandleAction
  self.setDocumentImpl = textEditorSetDocument
  self.getEventHandlersImpl = textEditorGetEventHandlers
  self.getActiveSubEditorImpl = textEditorGetActiveSubEditor
  self.handleActivateImpl = textEditorHandleActivate
  self.handleDeactivateImpl = textEditorHandleDeactivate
  discard self.displayMap.overlay.onUpdated.subscribe proc(args: (OverlayMap, OverlayMapSnapshot, Patch[OverlayPoint], seq[int])) =
    if not self.textEditorComponent.isNil:
      self.textEditorComponent.onOverlaysChanged.invoke((args[3],))
  discard self.displayMap.wrapMap.onUpdated.subscribe (args: (WrapMap, WrapMapSnapshot)) => self.handleWrapMapUpdated(args[0], args[1])
  discard self.displayMap.onUpdated.subscribe (args: (DisplayMap, DisplayMapSnapshot)) => self.handleDisplayMapUpdated(args[0], args[1])
  discard self.displayMap.diffMap.onInlineDiffsUpdated.subscribe (args: (DiffMap,)) => self.markDirty()

  assert initialSettings != nil
  self.config = self.configService.addStore("editor/" & $self.id, &"settings://editor/{self.id}", settings = initialSettings)
  discard self.config.onConfigChanged.subscribe proc(key: string) =
    # Keep this simple and cheap, this is called often
    self.configChanged = true
    self.markDirty()


  self.snippetComponent = newSnippetComponent()
  self.addComponent(self.snippetComponent)
  self.commandComponent = newCommandComponent()
  self.addComponent(self.commandComponent)
  self.commandComponent.executeCommandImpl = proc(cmd: string) =
    let (action, arg) = parseAction(cmd)
    discard self.handleAction(action, arg, false)

  self.textEditorComponent = newTextEditorComponent()
  self.textEditorComponent.displayMap = self.displayMap
  discard self.textEditorComponent.onSelectionsChanged2.subscribe proc(args: auto) =
    self.handleSelectionsChanged(args.old)
  self.addComponent(self.textEditorComponent)

  self.addComponent(newConfigComponent(self.config))

  self.decorations = newDecorationComponent(self.displayMap)
  self.addComponent(self.decorations)

  self.inlayHints = newInlayHintComponent(self.displayMap)
  self.addComponent(self.inlayHints)

  self.hoverComponent = newHoverComponent()
  self.addComponent(self.hoverComponent)

  self.contextLineComponent = newContextLineComponent()
  self.addComponent(self.contextLineComponent)

  self.moveFallbacks = proc(move: string, selections: openArray[Selection], count: int, args: openArray[LispVal], env: Env): seq[Selection] =
    self.applyMoveFallback(move, selections, count, args, env)

  self.addComponent(newMoveComponent(self.services, self.displayMap, self.moveFallbacks))

  self.searchComponent = newSearchComponent(self.config)
  self.addComponent(self.searchComponent)

  self.setDocument(document)

  self.startBlinkCursorTask()

  self.editors.registerEditor(self)
  self.eventBus.emit(&"editor/{self.id}/registered", $self.id)

  self.onFocusChangedHandle = self.platform.onFocusChanged.subscribe proc(focused: bool) = self.handleFocusChanged(focused)

  self.setDefaultMode(forceNotify = true)

  self.renderNuiImpl = proc(self: DocumentEditor, nui: var UiBuilder) {.gcsafe, raises: [].} =
    self.TextDocumentEditor.createUINui(nui)

  self.getMemoryStatsImpl = textEditorGetMemoryStats
  return self

proc textEditorGetStateJson*(self: DocumentEditor): JsonNode =
  let self = self.TextDocumentEditor
  let selection = if self.textEditorComponent.targetSelections.getSome(s) and s.len > 0:
    s.last.toSelection
  else:
    self.selection
  return %*{
    "selection": selection.toJson
  }

proc textEditorRestoreStateJson*(self: DocumentEditor, state: JsonNode) =
  let self = self.TextDocumentEditor
  if state.kind != JObject:
    return
  try:
    if state.hasKey("selection"):
      let selection = state["selection"].jsonTo Selection
      self.targetSelection = selection
      self.scrollToCursor()
      self.markDirty()
  except:
    log lvlError, &"Failed to restore state from json: {getCurrentExceptionMsg()}\n{state}"
