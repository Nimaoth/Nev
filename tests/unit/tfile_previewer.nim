discard """
  action: "run"
  cmd: "nim $target --undef:useDynlib $options -d:exposeScriptingApi=true $file"
  timeout: 500
  targets: "c"
"""

import std/[unittest, options, json]
import misc/[util, custom_logger, jsonex, id, custom_async]
import config_provider, service, document, document_editor, text_component, text_editor_component
import text/[text, text_editor, text_document]
import platform, input_handler/input_handler, command_service, layout/layout
import register, event_service, move_database, session, vfs_service, workspace, vfs
import image, file_previewer, finder, previewer
import nuigi
import scripting_api except TextDocumentEditor

gServices = Services()
gServices.addBuiltinServices()
gServices.getServiceChecked(PlatformService).setPlatform(Platform())

init_module_command_service()
init_module_vfs_service()
init_module_input_handler()
init_module_session()
init_module_workspace()
init_module_event_service()
init_module_move_database()
init_module_register()
init_module_layout()
init_module_text()
init_module_image()

gServices.waitForServices()

let editors = gServices.getServiceChecked(DocumentEditorService)
let testVfs = gServices.getServiceChecked(VFSService).vfs
let testPlatform = gServices.getServiceChecked(PlatformService).platform

testVfs.mount("ed://", newVFSInMemory())
waitFor testVfs.write("ed://test.png", "fake image bytes")
waitFor testVfs.write("ed://test.nim", "echo 1")

suite "File previewer non-text previews":
  test "image files are previewed through the document factory in their own view":
    testPlatform.loadImageImpl = proc(self: Platform, data: string): LoadedImage {.gcsafe, raises: [].} =
      LoadedImage(image: UiImageId(42), width: 100, height: 50)
    let previewer = newFilePreviewer(testVfs, gServices)
    let view = previewer.previewItem(FinderItem(data: "ed://test.png"))
    check view != nil
    check view of EditorView
    let editor = view.EditorView.editor
    check editor of ImageDocumentEditor
    check editor.currentDocument of ImageDocument
    previewer.deinit()
    testPlatform.loadImageImpl = nil

  test "text files fall back to the regular text preview (no view)":
    let previewer = newFilePreviewer(testVfs, gServices)
    let view = previewer.previewItem(FinderItem(data: "ed://test.nim"))
    check view == nil
    previewer.deinit()

  test "switching from an image back to a text file closes the image preview":
    testPlatform.loadImageImpl = proc(self: Platform, data: string): LoadedImage {.gcsafe, raises: [].} =
      LoadedImage(image: UiImageId(42), width: 100, height: 50)
    let previewer = newFilePreviewer(testVfs, gServices)
    let imageView = previewer.previewItem(FinderItem(data: "ed://test.png"))
    check imageView != nil
    let imageEditor = imageView.EditorView.editor
    let textView = previewer.previewItem(FinderItem(data: "ed://test.nim"))
    check textView == nil
    # The image editor is closed on the next async poll (deferred so its GPU
    # texture isn't released while a frame may still reference it).
    waitFor sleepAsync(1.milliseconds)
    check editors.getEditor(imageEditor.id).isNone
    previewer.deinit()
    testPlatform.loadImageImpl = nil

  test "previewing the same image twice reuses the view":
    testPlatform.loadImageImpl = proc(self: Platform, data: string): LoadedImage {.gcsafe, raises: [].} =
      LoadedImage(image: UiImageId(42), width: 100, height: 50)
    let previewer = newFilePreviewer(testVfs, gServices)
    let view1 = previewer.previewItem(FinderItem(data: "ed://test.png"))
    let view2 = previewer.previewItem(FinderItem(data: "ed://test.png"))
    check view1 != nil
    check view1 == view2
    previewer.deinit()
    testPlatform.loadImageImpl = nil
