import std/options
import wit_types, wit_runtime
import types

proc editorActiveEditorImported(options: uint8; retArea: int32) {.
    importc: "nev:plugins/editor.active-editor".}

proc activeEditor*(options: ActiveEditorFlags): Option[Editor] =
  result = default(Option[Editor])
  var
    retArea: array[16, uint8] = [
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8
    ]
    optionsData: uint8
  optionsData = cast[uint8](options)
  editorActiveEditorImported(optionsData, cast[int32](retArea[0].addr))
  if cast[ptr int64](retArea[0].addr)[] != 0:
    let editor = Editor(id: convert(cast[ptr uint64](retArea[8].addr)[], uint64))
    result = editor.some

proc editorGetDocumentImported(editor: uint64; retArea: int32) {.
    importc: "nev:plugins/editor.get-document".}

proc getDocument*(editor: Editor): Option[Document] =
  result = default(Option[Document])
  var
    retArea: array[16, uint8] = [
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
      0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8
    ]
  editorGetDocumentImported(editor.id, cast[int32](retArea[0].addr))
  if cast[ptr int64](retArea[0].addr)[] != 0:
    let document = Document(id: convert(cast[ptr uint64](retArea[8].addr)[], uint64))
    result = document.some
