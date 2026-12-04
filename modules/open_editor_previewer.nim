import previewer
import document_editor
import service

const currentSourcePath2 = currentSourcePath()
include module_base

{.push modrtl, gcsafe, raises: [].}
proc newOpenEditorPreviewer*(): Previewer
{.pop.}

when implModule:
  import std/[options, strformat, strutils, tables]
  import nimsumtree/[rope]
  import misc/[util, custom_logger, custom_async, jsonex, id, event]
  import scripting_api except DocumentEditor, TextDocumentEditor, AstDocumentEditor
  import finder, text_editor_component, document, view, input_handler/input_handler
  from nuigi import UiBuilder

  logCategory "open-editor-previewer"

  type
    OpenEditorPreviewView = ref object of View
      editor: DocumentEditor

    OpenEditorPreviewer* = ref object of Previewer
      editor*: DocumentEditor
      editors: DocumentEditorService
      customPreviewEditor: DocumentEditor
      customPreviewView: View
      customPreviewSourceId: EditorIdNew
      customPreviewDirtyHandle: Id

  proc newOpenEditorPreviewView(editor: DocumentEditor): View =
    let previewView = OpenEditorPreviewView(editor: editor)
    previewView.renderNuiImpl = proc(self: View, nui: var UiBuilder) {.gcsafe, raises: [].} =
      self.resetDirty()
      self.OpenEditorPreviewView.editor.renderNui(nui)
    previewView.activateImpl = proc(self: View) =
      self.active = true
      self.OpenEditorPreviewView.editor.active = true
    previewView.deactivateImpl = proc(self: View) =
      self.active = false
      self.OpenEditorPreviewView.editor.active = false
    previewView.markDirtyImpl = proc(self: View, notify: bool) =
      self.markDirtyBase(notify)
      self.OpenEditorPreviewView.editor.markDirty(notify)
    previewView.getEventHandlersImpl = proc(self: View, inject: Table[string, EventHandler]): seq[EventHandler] =
      self.OpenEditorPreviewView.editor.getEventHandlers(inject)
    return previewView

  proc closePreviewEditorDeferred(editors: DocumentEditorService, editor: DocumentEditor) {.async: (raises: []).} =
    try:
      await sleepAsync(0.milliseconds)
    except CancelledError:
      return
    editors.closeEditor(editor)

  proc closeCustomPreview(self: OpenEditorPreviewer) {.gcsafe, raises: [].} =
    if self.customPreviewEditor.isNotNil:
      self.customPreviewEditor.onMarkedDirty.unsubscribe(self.customPreviewDirtyHandle)
      asyncSpawn closePreviewEditorDeferred(self.editors, self.customPreviewEditor)
    self.customPreviewEditor = nil
    self.customPreviewView = nil

  proc deinitImpl(self: OpenEditorPreviewer) =
    self.closeCustomPreview()
    # logScope lvlInfo, &"[deinit] Destroying open editor previewer"
    self[] = default(typeof(self[]))

  proc previewItemViewImpl(self: Previewer, item: FinderItem): View =
    let self = self.OpenEditorPreviewer

    if item.data.startsWith("view:"):
      self.closeCustomPreview()
      return nil

    let editorId = item.data.parseBiggestUInt.EditorIdNew.catch:
      self.closeCustomPreview()
      return nil

    let editorToPreview = self.editors.getEditor(editorId).getOr:
      self.closeCustomPreview()
      return nil

    let document = editorToPreview.currentDocument
    if document.isNil or editorToPreview.getTextEditorComponent().isSome:
      self.closeCustomPreview()
      return nil

    if self.customPreviewView.isNotNil and
        self.customPreviewSourceId == editorId and
        self.customPreviewEditor.currentDocument == document:
      return self.customPreviewView

    self.closeCustomPreview()

    let previewEditor = self.editors.createEditorForDocument(document, %%*{
      "usage": "preview",
    }).getOr:
      log lvlError, fmt"Failed to create editor preview for '{document.filename}'"
      return nil

    let previewView = newOpenEditorPreviewView(previewEditor)
    self.customPreviewEditor = previewEditor
    self.customPreviewView = previewView
    self.customPreviewSourceId = editorId
    self.customPreviewDirtyHandle = previewEditor.onMarkedDirty.subscribe proc() {.gcsafe, raises: [].} =
      previewView.markDirtyBase()

    return previewView

  proc previewItemImpl(self: OpenEditorPreviewer, item: FinderItem, editor: DocumentEditor) =
    # logScope lvlInfo, &"previewItem {item}"

    if item.data.startsWith("view:"):
      self.closeCustomPreview()
      self.editor = nil
      return

    self.closeCustomPreview()
    self.editor = editor

    let editorId = item.data.parseBiggestUInt.EditorId.catch:
      log lvlError, fmt"Failed to parse editor id from data '{item}'"
      return

    let editorToPreview = getServiceChecked(DocumentEditorService).getEditor(editorId.EditorIdNew).getOr:
      return

    let tecToPreview = editorToPreview.getTextEditorComponent().getOr:
      return

    let tec = editor.getTextEditorComponent().getOr:
      return

    editor.setDocument(editorToPreview.currentDocument)
    tec.selection = tecToPreview.selection
    tec.centerCursor(point(0, 0), 0, snap = true)

  proc newOpenEditorPreviewer*(): Previewer =
    let res = OpenEditorPreviewer()
    res.editors = getServiceChecked(DocumentEditorService)
    res.previewItemImpl = proc(self: Previewer, item: FinderItem, editor: DocumentEditor) = previewItemImpl(self.OpenEditorPreviewer, item, editor)
    res.previewItemImpl2 = proc(self: Previewer, item: FinderItem): View = previewItemViewImpl(self, item)
    res.deinitImpl = proc(self: Previewer) = deinitImpl(self.OpenEditorPreviewer)
    res.renderNuiImpl = proc(self: Previewer, nui: var UiBuilder) =
      let self = self.OpenEditorPreviewer
      if self.editor.isNotNil:
        self.editor.renderNui(nui)

    return res
