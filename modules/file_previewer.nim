#use vfs_service workspace layout
import document_editor
import previewer
import vfs, service

const currentSourcePath2 = currentSourcePath()
include module_base

{.push modrtl, gcsafe, raises: [].}
proc newFilePreviewer*(vfs: VFS, services: Services, openNewDocuments: bool = false, reuseExistingDocuments: bool = true): Previewer
proc filePreviewerEditor(self: Previewer): DocumentEditor
{.pop.}

proc editor*(self: Previewer): DocumentEditor = filePreviewerEditor(self)

when implModule:
  import std/[tables, json, options, strformat, strutils]
  import nimsumtree/[rope]
  import misc/[util, custom_logger, delayed_task, custom_async, myjsonutils, array_set, jsonex, rope_utils, id, event]
  import scripting_api except DocumentEditor, TextDocumentEditor, AstDocumentEditor
  import vcs, finder
  import document, text_component, move_component, text_editor_component, command_component
  import view, layout/layout
  from nuigi import UiBuilder

  logCategory "file-previewer"

  type
    FilePreviewer* = ref object of Previewer
      services*: Services
      editors*: DocumentEditorService
      vfs: VFS
      editor*: DocumentEditor
      tempDocument: Document
      reuseExistingDocuments: bool
      openNewDocuments: bool
      revision: int
      triggerLoadTask: DelayedTask
      currentPath: string
      currentIsFile: Option[bool]
      currentLocation: Option[Cursor]
      currentStaged: bool
      currentDiff: bool
      currentDiffTarget: string
      currentLoadTask: Future[void]
      customPreviewEditor: DocumentEditor
      customPreviewView: EditorView
      customPreviewPath: string
      customPreviewDirtyHandle: Id

  proc filePreviewerEditor(self: Previewer): DocumentEditor =
    return self.FilePreviewer.editor

  proc filePreviewerDeinit*(self: Previewer) {.gcsafe, raises: [].}
  proc filePreviewerDelayPreview*(self: Previewer) {.gcsafe, raises: [].}
  proc filePreviewerPreviewItem*(self: Previewer, item: FinderItem, editor: DocumentEditor) {.gcsafe, raises: [].}
  proc filePreviewerPreviewItemView*(self: Previewer, item: FinderItem): View {.gcsafe, raises: [].}

  proc newFilePreviewer*(vfs: VFS, services: Services, openNewDocuments: bool = false, reuseExistingDocuments: bool = true): Previewer =
    let res = FilePreviewer()
    res.services = services
    res.editors = services.getServiceChecked(DocumentEditorService)
    res.vfs = vfs

    res.openNewDocuments = openNewDocuments
    res.reuseExistingDocuments = reuseExistingDocuments
    res.tempDocument = res.editors.createDocument("text", "", load = false, %%*{
      "usage": "temp-preview",
      "createLanguageServer": false,
    })
    res.tempDocument.readOnly = true

    res.editors.pinnedDocuments.incl res.tempDocument
    res.previewItemImpl = filePreviewerPreviewItem
    res.previewItemImpl2 = filePreviewerPreviewItemView
    res.delayPreviewImpl = filePreviewerDelayPreview
    res.deinitImpl = filePreviewerDeinit
    res.renderNuiImpl = proc(self: Previewer, nui: var UiBuilder) =
      let self = self.FilePreviewer
      if self.editor.isNotNil:
        self.editor.renderNui(nui)

    return res

  proc closePreviewEditorDeferred(editors: DocumentEditorService, editor: DocumentEditor) {.async: (raises: []).} =
    # Close on the next async poll, i.e. after the current frame has been
    # rendered. Closing synchronously would release the document's GPU texture
    # while render commands referencing it may still be pending, which crashes
    # the renderer when switching between two image previews.
    try:
      await sleepAsync(0.milliseconds)
    except CancelledError:
      return
    editors.closeEditor(editor)

  proc closeCustomPreview(self: FilePreviewer) {.gcsafe, raises: [].} =
    ## Destroys the editor/view created for a non-text preview, if any. The
    ## underlying document is only closed if no other editor still uses it.
    if self.customPreviewEditor.isNotNil:
      self.customPreviewEditor.onMarkedDirty.unsubscribe(self.customPreviewDirtyHandle)
      asyncSpawn closePreviewEditorDeferred(self.editors, self.customPreviewEditor)
    self.customPreviewEditor = nil
    self.customPreviewView = nil
    self.customPreviewPath = ""

  proc filePreviewerDeinit*(self: Previewer) =
    let self = self.FilePreviewer
    logScope lvlInfo, &"[deinit] Destroying file previewer"

    self.closeCustomPreview()

    self.editors.pinnedDocuments.excl self.tempDocument

    if self.triggerLoadTask.isNotNil:
      self.triggerLoadTask.deinit()
    if self.tempDocument.isNotNil:
      self.tempDocument.deinit()

    self[] = default(typeof(self[]))

  proc itemDiffTarget(item: FinderItem): string =
    ## Items may carry a `diffTarget` (the old side of the diff, e.g. a file at a parent commit).
    try:
      let json = item.data.parseJson
      if json.kind == JObject and json.hasKey("diffTarget") and json["diffTarget"].kind == JString:
        return json["diffTarget"].getStr
    except CatchableError:
      discard

  proc startPreviewDiff(self: FilePreviewer) =
    let commands = self.editor.getCommandComponent().get
    if self.currentDiffTarget.len > 0:
      commands.executeCommand(&"""start-diff {$(%self.currentDiffTarget)} true""")
    elif self.currentDiff:
      commands.executeCommand(&"""start-diff "" true {self.currentStaged}""")
    else:
      commands.executeCommand(&"""close-diff""")

  proc loadAsync(self: FilePreviewer): Future[void] {.async.} =
    let revision = self.revision
    let path = self.currentPath
    let location = self.currentLocation
    let editor = self.editor
    let isFile = self.currentIsFile.get(true)

    logScope lvlInfo, &"loadAsync '{path}', (staged: {self.currentStaged}, is file: {isFile}, reuse existing: {self.reuseExistingDocuments}, open new: {self.openNewDocuments})"

    let document = if self.currentStaged or self.currentDiffTarget.len > 0 or not self.reuseExistingDocuments or not isFile:
      Document.none
    elif self.openNewDocuments:
      self.editors.getOrOpenDocument(path)
    else:
      self.editors.getDocumentByPath(path)

    if document.getSome(doc):
      if doc.getTextComponent().isSome:
        log lvlInfo, &"[loadAsync] Show preview using existing document for '{path}'"
        editor.setDocument(doc)
      else:
        # Non-text document (e.g. an image): the preview editor is a text editor,
        # so show a placeholder instead of loading the raw file content.
        log lvlInfo, &"[loadAsync] Show placeholder preview for non-text document '{path}'"
        if self.tempDocument.isNil or not self.tempDocument.isInitialized:
          log lvlInfo, fmt"Discard file load of '{path}' because preview editor was destroyed"
          return

        if self.revision > revision or editor.currentDocument.isNil:
          log lvlInfo, fmt"Discard file load of '{path}' because a newer one was requested"
          return

        self.tempDocument.getTextComponent().get.setFileAndContent(path, Rope.new("[No text preview available for this file type]"))
        editor.setDocument(self.tempDocument)

    elif self.tempDocument.isNotNil:
      logScope lvlInfo, &"[loadAsync] Show preview using temp document for '{path}'"
      var content = Rope.new()

      var fileKind = FileKind.File
      if self.currentIsFile.getSome(isFile):
        if isFile:
          fileKind = FileKind.File
        else:
          fileKind = FileKind.Directory
      else:
        let kind = self.vfs.getFileKind(path).await
        if kind.isSome:
          fileKind = kind.get
        else:
          log lvlError, &"Unknown file or directory '{path}'"
          return

      case fileKind
      of FileKind.File:
        try:
          self.vfs.readRope(path, content.addr).await
        except InvalidUtf8Error as e:
          log lvlWarn, &"Failed to load file: {e.msg}"
          content = Rope.new(e.msg)
        except IOError as e:
          log lvlError, &"Failed to load file: {e.msg}"
          content = Rope.new(e.msg)

      of FileKind.Directory:
        let listing = await self.vfs.getDirectoryListing(path)

        for name in listing.folders:
          content.add &"D {name}\n"

        for name in listing.files:
          content.add &"F {name}\n"

      if editor.currentDocument.isNil:
        log lvlInfo, fmt"Discard file load of '{path}' because preview editor was destroyed"
        return

      if self.revision > revision or editor.currentDocument.isNil:
        log lvlInfo, fmt"Discard file load of '{path}' because a newer one was requested"
        return

      if editor.currentDocument.isNil:
        log lvlInfo, fmt"Discard file load of '{path}' because preview editor was destroyed"
        return

      if self.tempDocument.isNil or not self.tempDocument.isInitialized:
        log lvlInfo, fmt"Discard file load of '{path}' because preview editor was destroyed"
        return

      if self.revision > revision or editor.currentDocument.isNil:
        log lvlInfo, fmt"Discard file load of '{path}' because a newer one was requested"
        return

      self.tempDocument.getTextComponent().get.setFileAndContent(path, content.move)
      editor.setDocument(self.tempDocument)

    let te = editor.getTextEditorComponent().getOr:
      return

    if location.getSome(location):
      te.targetSelection = location.toSelection.toRange
      te.centerCursor(location.toPoint, snap = true)
    else:
      te.targetSelection = point(0, 0).toRange
      te.centerCursor(point(0, 0), snap = true)

    self.startPreviewDiff()

    editor.markDirty()

  proc filePreviewerDelayPreview*(self: Previewer) =
    let self = self.FilePreviewer
    if self.triggerLoadTask.isNotNil and self.triggerLoadTask.isActive:
      self.triggerLoadTask.reschedule()

  proc filePreviewerPreviewItemView*(self: Previewer, item: FinderItem): View =
    ## Previews non-text files (e.g. images) by opening them through the document
    ## factories and rendering the resulting editor in its own view. Returns nil
    ## for text files and directories so the regular text preview is used instead.
    let self = self.FilePreviewer

    var path: string
    var isFile = bool.none

    let fileInfo = item.data.parseJson.jsonTo(VCSFileInfo, Joptions(allowExtraKeys: true)).some.catch: VCSFileInfo.none
    if fileInfo.isSome:
      path = fileInfo.get.path
      isFile = true.some
    else:
      let infos = item.parsePathAndLocationFromItemData.getOr:
        return nil
      path = infos.path
      isFile = infos.isFile

    # Directories are previewed as text listings by the regular preview.
    if isFile.isSome and not isFile.get:
      self.closeCustomPreview()
      return nil

    # A file is not a text file if any non-text document factory can open it.
    var isNonText = false
    for factory in self.editors.getDocumentFactoriesForFile(path):
      if factory.kind != "text":
        isNonText = true
        break

    if not isNonText:
      self.closeCustomPreview()
      return nil

    # The text preview editor is not used for non-text files, so don't let a
    # pending text load run against a stale path.
    if self.triggerLoadTask.isNotNil:
      self.triggerLoadTask.pause()

    # Reuse the preview if it already shows this file.
    if self.customPreviewView.isNotNil and self.customPreviewPath == path:
      return self.customPreviewView

    self.closeCustomPreview()

    var document = Document.none
    var opened = false
    if self.reuseExistingDocuments:
      document = self.editors.getDocumentByPath(path)
    if document.isNone:
      document = self.editors.openDocument(path)
      opened = true

    let doc = document.getOr:
      log lvlError, &"[previewItemView] Failed to open document for '{path}'"
      return nil

    if opened:
      doc.usage = "temp-preview"

    if doc.getTextComponent().isSome:
      # The factory produced a text document after all; use the regular text
      # preview. tryCloseDocument only closes it if no other editor uses it.
      self.editors.tryCloseDocument(doc)
      return nil

    let editor = self.editors.createEditorForDocument(doc, %%*{
      "usage": "preview",
    }).getOr:
      log lvlError, &"[previewItemView] Failed to create editor for '{path}'"
      self.editors.tryCloseDocument(doc)
      return nil

    let view = newEditorView(editor, doc)
    self.customPreviewEditor = editor
    self.customPreviewView = view
    self.customPreviewPath = path
    self.customPreviewDirtyHandle = editor.onMarkedDirty.subscribe proc() {.gcsafe, raises: [].} =
      view.markDirtyBase()

    log lvlInfo, &"[previewItemView] Show non-text preview for '{path}'"
    return view

  proc filePreviewerPreviewItem*(self: Previewer, item: FinderItem, editor: DocumentEditor) =
    let self = self.FilePreviewer
    # logScope lvlInfo, &"previewItem {item}"

    self.closeCustomPreview()

    inc self.revision
    self.editor = editor

    var path: string
    var location: Option[Cursor]
    var isFile = bool.none

    let diffTarget = itemDiffTarget(item)
    var fileInfo = VCSFileInfo.none
    if diffTarget.len == 0:
      fileInfo = item.data.parseJson.jsonTo(VCSFileInfo, Joptions(allowExtraKeys: true)).some.catch: VCSFileInfo.none
    if fileInfo.isSome:
      path = fileInfo.get.path
      isFile = true.some
    else:
      let infos = item.parsePathAndLocationFromItemData.getOr:
        log lvlError, fmt"Failed to preview item because of invalid data format. " &
          fmt"Expected path or json object with path property {item}"
        return
      path = infos.path
      location = infos.location
      isFile = infos.isFile
    if diffTarget.len > 0:
      isFile = true.some
    self.currentDiffTarget = diffTarget

    if fileInfo.getSome(fileInfo) and not fileInfo.isUntracked:
      self.currentDiff = true
      if fileInfo.stagedStatus != None:
        self.currentStaged = true
      else:
        self.currentStaged = false
    else:
      self.currentDiff = false
      self.currentStaged = false

    # log lvlInfo, &"[previewItem] Request preview for '{path}' at {location}"

    self.currentPath = path
    self.currentLocation = location
    self.currentIsFile = isFile
    let te = editor.getTextEditorComponent().get

    if self.editor.currentDocument.filename == path and self.editor.currentDocument.staged == self.currentStaged:
      if location.getSome(location):
        te.targetSelection = location.toSelection.toRange
        te.centerCursor(location.toPoint, snap = true)
      else:
        te.targetSelection = point(0, 0).toRange
        te.centerCursor(point(0, 0), snap = true)

      self.startPreviewDiff()

      self.triggerLoadTask.pause()

    else:
      if self.triggerLoadTask.isNil:
        self.triggerLoadTask = startDelayed(100, repeat=false):
          if self.currentLoadTask != nil:
            self.currentLoadTask.cancelSoon()
            self.currentLoadTask = nil
          self.currentLoadTask = self.loadAsync()
      else:
        self.triggerLoadTask.reschedule()
