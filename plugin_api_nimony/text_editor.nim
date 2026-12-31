
{.push, hint[DuplicateModuleImport]: off.}
import
  std / [options]

from std / unicode import Rune

{.feature: "assumeSync".}
{.feature: "lenientnils".}
{.feature: "varToverloads".}
import
  wit_types, wit_runtime

{.pop.}
import
  types

import
  commands

import
  results

type
  ScrollBehaviour* = enum
    CenterAlways = "center-always", CenterOffscreen = "center-offscreen",
    CenterMargin = "center-margin", ScrollToMargin = "scroll-to-margin",
    TopOfScreen = "top-of-screen"
  ScrollSnapBehaviour* = enum
    Never = "never", Always = "always",
    MinDistanceOffscreen = "min-distance-offscreen",
    MinDistanceCenter = "min-distance-center"
proc textEditorActiveTextEditorImported(a0: uint8; a1: int32): void {.
    importc: "nev:plugins/text-editor.active-text-editor".}
proc activeTextEditor*(options: ActiveEditorFlags): Option[TextEditor] {.
    nodestroy.} =
  ## Returns a handle for the currently active text editor.
  result = default(Option[TextEditor])
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint8 = default(uint8)
  arg0 = cast[uint8](options)
  textEditorActiveTextEditorImported(arg0, cast[int32](retArea[0].addr))
  if cast[ptr int64](retArea[0].addr)[] != 0:
    var temp: TextEditor = default(TextEditor)
    temp.id = convert(cast[ptr uint64](retArea[8].addr)[], uint64)
    result = temp.some

proc textEditorGetDocumentImported(a0: uint64; a1: int32): void {.
    importc: "nev:plugins/text-editor.get-document".}
proc getDocument*(editor: TextEditor): Option[TextDocument] {.nodestroy.} =
  ## Returns the text document the given editor is currently editing.
  result = default(Option[TextDocument])
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorGetDocumentImported(arg0, cast[int32](retArea[0].addr))
  if cast[ptr int64](retArea[0].addr)[] != 0:
    var temp: TextDocument = default(TextDocument)
    temp.id = convert(cast[ptr uint64](retArea[8].addr)[], uint64)
    result = temp.some

proc textEditorAsTextEditorImported(a0: uint64; a1: int32): void {.
    importc: "nev:plugins/text-editor.as-text-editor".}
proc asTextEditor*(editor: Editor): Option[TextEditor] {.nodestroy.} =
  ## Try to cast the given editor handle to a text editor handle.
  result = default(Option[TextEditor])
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorAsTextEditorImported(arg0, cast[int32](retArea[0].addr))
  if cast[ptr int64](retArea[0].addr)[] != 0:
    var temp: TextEditor = default(TextEditor)
    temp.id = convert(cast[ptr uint64](retArea[8].addr)[], uint64)
    result = temp.some

proc textEditorAsTextDocumentImported(a0: uint64; a1: int32): void {.
    importc: "nev:plugins/text-editor.as-text-document".}
proc asTextDocument*(document: Document): Option[TextDocument] {.nodestroy.} =
  ## Try to cast the given document handle to a text document handle.
  result = default(Option[TextDocument])
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
  arg0 = document.id
  textEditorAsTextDocumentImported(arg0, cast[int32](retArea[0].addr))
  if cast[ptr int64](retArea[0].addr)[] != 0:
    var temp: TextDocument = default(TextDocument)
    temp.id = convert(cast[ptr uint64](retArea[8].addr)[], uint64)
    result = temp.some

proc textEditorAllTextEditorsImported(a0: int32): void {.
    importc: "nev:plugins/text-editor.all-text-editors".}
proc allTextEditors*(): WitList[TextEditor] {.nodestroy.} =
  result = default(WitList[TextEditor])
  var retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
  textEditorAllTextEditorsImported(cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorCommandImported(a0: uint64; a1: int32; a2: int32; a3: int32;
                               a4: int32; a5: int32): void {.
    importc: "nev:plugins/text-editor.command".}
proc command*(editor: TextEditor; name: WitString; arguments: WitString): Result[
    WitString, CommandError] {.nodestroy.} =
  ## Run the given command on the given text editor. This requires 'command' permissions.
  result = default(Result[WitString, CommandError])
  var
    retArea: array[24, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: int32 = default(int32)
    arg4: int32 = default(int32)
  arg0 = editor.id
  if name.len > 0:
    arg1 = cast[int32](name[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](name.len)
  if arguments.len > 0:
    arg3 = cast[int32](arguments[0].addr)
  else:
    arg3 = 0.int32
  arg4 = cast[int32](arguments.len)
  textEditorCommandImported(arg0, arg1, arg2, arg3, arg4,
                            cast[int32](retArea[0].addr))
  if cast[ptr int32](retArea[0].addr)[] == 0:
    var tempOk: WitString = default(WitString)
    tempOk = ws(cast[ptr char](cast[ptr int32](retArea[4].addr)[]),
                cast[ptr int32](retArea[8].addr)[])
    result = results.Result[WitString, CommandError].ok(tempOk)
  else:
    var tempErr: CommandError = default(CommandError)
    tempErr = cast[CommandError](cast[ptr int32](retArea[4].addr)[])
    result = results.Result[WitString, CommandError].err(tempErr)

proc textEditorRecordCurrentCommandImported(a0: uint64; a1: int32; a2: int32): void {.
    importc: "nev:plugins/text-editor.record-current-command".}
proc recordCurrentCommand*(editor: TextEditor; registers: WitList[WitString]): void {.
    nodestroy.} =
  ## Records the current command being executed to the given registers.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
  arg0 = editor.id
  if registers.len > 0:
    arg1 = cast[int32](registers[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](registers.len)
  textEditorRecordCurrentCommandImported(arg0, arg1, arg2)

proc textEditorHideCompletionsImported(a0: uint64): void {.
    importc: "nev:plugins/text-editor.hide-completions".}
proc hideCompletions*(editor: TextEditor): void {.nodestroy.} =
  ## Hides any open completion popups in the editor.
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorHideCompletionsImported(arg0)

proc textEditorScrollToCursorImported(a0: uint64; a1: int8; a2: int8;
                                      a3: float32): void {.
    importc: "nev:plugins/text-editor.scroll-to-cursor".}
proc scrollToCursor*(editor: TextEditor; behaviour: Option[ScrollBehaviour];
                     relativePosition: float32): void {.nodestroy.} =
  ## Scroll the view to bring the cursor into view. The behaviour determines how the cursor is positioned.
  ## `relativePosition` determines the vertical position of the cursor within the viewport (0 = top, 1 = bottom).
  var
    arg0: uint64 = default(uint64)
    arg1: int8 = default(int8)
    arg2: int8 = default(int8)
    arg3: float32 = default(float32)
  arg0 = editor.id
  arg1 = behaviour.isSome.int8
  if behaviour.isSome:
    arg2 = cast[int8](behaviour.get)
  arg3 = relativePosition
  textEditorScrollToCursorImported(arg0, arg1, arg2, arg3)

proc textEditorUpdateTargetColumnImported(a0: uint64): void {.
    importc: "nev:plugins/text-editor.update-target-column".}
proc updateTargetColumn*(editor: TextEditor): void {.nodestroy.} =
  ## Updates the target column (the column the cursor tries to keep when moving up/down).
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorUpdateTargetColumnImported(arg0)

proc textEditorGetUsageImported(a0: uint64; a1: int32): void {.
    importc: "nev:plugins/text-editor.get-usage".}
proc getUsage*(editor: TextEditor): WitString {.nodestroy.} =
  ## Returns the usage describing what the editor is used for (e.g command line, search bar, normal etc).
  result = default(WitString)
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorGetUsageImported(arg0, cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorGetRevisionImported(a0: uint64): int32 {.
    importc: "nev:plugins/text-editor.get-revision".}
proc getRevision*(editor: TextEditor): int32 {.nodestroy.} =
  ## Returns the current revision number of the document.
  result = default(int32)
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  let res = textEditorGetRevisionImported(arg0)
  result = convert(res, int32)

proc textEditorSetModeImported(a0: uint64; a1: int32; a2: int32; a3: bool): void {.
    importc: "nev:plugins/text-editor.set-mode".}
proc setMode*(editor: TextEditor; mode: WitString; exclusive: bool): void {.
    nodestroy.} =
  ## Sets the editor mode. If exclusive is true, all other modes are removed.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: bool = default(bool)
  arg0 = editor.id
  if mode.len > 0:
    arg1 = cast[int32](mode[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](mode.len)
  arg3 = exclusive
  textEditorSetModeImported(arg0, arg1, arg2, arg3)

proc textEditorModeImported(a0: uint64; a1: int32): void {.
    importc: "nev:plugins/text-editor.mode".}
proc mode*(editor: TextEditor): WitString {.nodestroy.} =
  ## Returns the current mode.
  result = default(WitString)
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorModeImported(arg0, cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorModesImported(a0: uint64; a1: int32): void {.
    importc: "nev:plugins/text-editor.modes".}
proc modes*(editor: TextEditor): WitList[WitString] {.nodestroy.} =
  ## Returns all active modes.
  result = default(WitList[WitString])
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorModesImported(arg0, cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorClearTabStopsImported(a0: uint64): void {.
    importc: "nev:plugins/text-editor.clear-tab-stops".}
proc clearTabStops*(editor: TextEditor): void {.nodestroy.} =
  ## Clears all tab stops.
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorClearTabStopsImported(arg0)

proc textEditorUndoImported(a0: uint64): void {.
    importc: "nev:plugins/text-editor.undo".}
proc undo*(editor: TextEditor): void {.nodestroy.} =
  ## Undo the last change.
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorUndoImported(arg0)

proc textEditorRedoImported(a0: uint64): void {.
    importc: "nev:plugins/text-editor.redo".}
proc redo*(editor: TextEditor): void {.nodestroy.} =
  ## Redo the last undone change.
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorRedoImported(arg0)

proc textEditorStartTransactionImported(a0: uint64): void {.
    importc: "nev:plugins/text-editor.start-transaction".}
proc startTransaction*(editor: TextEditor): void {.nodestroy.} =
  ## Start a transaction. Every edit until `end-transaction` will be grouped together and undone in one go.
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorStartTransactionImported(arg0)

proc textEditorEndTransactionImported(a0: uint64): void {.
    importc: "nev:plugins/text-editor.end-transaction".}
proc endTransaction*(editor: TextEditor): void {.nodestroy.} =
  ## End the current transaction.
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorEndTransactionImported(arg0)

proc textEditorCopyImported(a0: uint64; a1: int32; a2: int32; a3: bool): void {.
    importc: "nev:plugins/text-editor.copy".}
proc copy*(editor: TextEditor; register: WitString; inclusiveEnd: bool): void {.
    nodestroy.} =
  ## Copy the current selection to the specified register. If inclusiveEnd is true, the selection includes the character at the end position.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: bool = default(bool)
  arg0 = editor.id
  if register.len > 0:
    arg1 = cast[int32](register[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](register.len)
  arg3 = inclusiveEnd
  textEditorCopyImported(arg0, arg1, arg2, arg3)

proc textEditorPasteImported(a0: uint64; a1: int32; a2: int32; a3: int32;
                             a4: int32; a5: bool): void {.
    importc: "nev:plugins/text-editor.paste".}
proc paste*(editor: TextEditor; selections: WitList[Selection];
            register: WitString; inclusiveEnd: bool): void {.nodestroy.} =
  ## Paste the contents of the register at the given selections.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: int32 = default(int32)
    arg4: int32 = default(int32)
    arg5: bool = default(bool)
  arg0 = editor.id
  if selections.len > 0:
    arg1 = cast[int32](selections[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](selections.len)
  if register.len > 0:
    arg3 = cast[int32](register[0].addr)
  else:
    arg3 = 0.int32
  arg4 = cast[int32](register.len)
  arg5 = inclusiveEnd
  textEditorPasteImported(arg0, arg1, arg2, arg3, arg4, arg5)

proc textEditorAutoShowCompletionsImported(a0: uint64): void {.
    importc: "nev:plugins/text-editor.auto-show-completions".}
proc autoShowCompletions*(editor: TextEditor): void {.nodestroy.} =
  ## Show completions if available.
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorAutoShowCompletionsImported(arg0)

proc textEditorToggleLineCommentImported(a0: uint64): void {.
    importc: "nev:plugins/text-editor.toggle-line-comment".}
proc toggleLineComment*(editor: TextEditor): void {.nodestroy.} =
  ## Toggle line comments for the current selection using the language's comment style.
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorToggleLineCommentImported(arg0)

proc textEditorInsertTextImported(a0: uint64; a1: int32; a2: int32; a3: bool): void {.
    importc: "nev:plugins/text-editor.insert-text".}
proc insertText*(editor: TextEditor; text: WitString; autoIndent: bool): void {.
    nodestroy.} =
  ## Insert text at the current cursor position(s). If auto-indent is true, the text will be auto-indented.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: bool = default(bool)
  arg0 = editor.id
  if text.len > 0:
    arg1 = cast[int32](text[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](text.len)
  arg3 = autoIndent
  textEditorInsertTextImported(arg0, arg1, arg2, arg3)

proc textEditorOpenSearchBarImported(a0: uint64; a1: int32; a2: int32; a3: bool;
                                     a4: bool): void {.
    importc: "nev:plugins/text-editor.open-search-bar".}
proc openSearchBar*(editor: TextEditor; query: WitString; scrollToPreview: bool;
                    selectResult: bool): void {.nodestroy.} =
  ## Open the interactive search bar with the given initial query.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: bool = default(bool)
    arg4: bool = default(bool)
  arg0 = editor.id
  if query.len > 0:
    arg1 = cast[int32](query[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](query.len)
  arg3 = scrollToPreview
  arg4 = selectResult
  textEditorOpenSearchBarImported(arg0, arg1, arg2, arg3, arg4)

proc textEditorSetSearchQueryFromMoveImported(a0: uint64; a1: int32; a2: int32;
    a3: int32; a4: int32; a5: int32; a6: int32; a7: int32; a8: int32): void {.
    importc: "nev:plugins/text-editor.set-search-query-from-move".}
proc setSearchQueryFromMove*(editor: TextEditor; move: WitString; count: int32;
                             prefix: WitString; suffix: WitString): Selection {.
    nodestroy.} =
  ## Set the search query by applying the given move to the current selection.
  ## 'prefix' and 'suffix' are appended to the string after escaping.
  result = default(Selection)
  var
    retArea: array[40, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: int32 = default(int32)
    arg4: int32 = default(int32)
    arg5: int32 = default(int32)
    arg6: int32 = default(int32)
    arg7: int32 = default(int32)
  arg0 = editor.id
  if move.len > 0:
    arg1 = cast[int32](move[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](move.len)
  arg3 = count
  if prefix.len > 0:
    arg4 = cast[int32](prefix[0].addr)
  else:
    arg4 = 0.int32
  arg5 = cast[int32](prefix.len)
  if suffix.len > 0:
    arg6 = cast[int32](suffix[0].addr)
  else:
    arg6 = 0.int32
  arg7 = cast[int32](suffix.len)
  textEditorSetSearchQueryFromMoveImported(arg0, arg1, arg2, arg3, arg4, arg5,
      arg6, arg7, cast[int32](retArea[0].addr))
  result.first.line = convert(cast[ptr int32](retArea[0].addr)[], int32)
  result.first.column = convert(cast[ptr int32](retArea[4].addr)[], int32)
  result.last.line = convert(cast[ptr int32](retArea[8].addr)[], int32)
  result.last.column = convert(cast[ptr int32](retArea[12].addr)[], int32)

proc textEditorSetSearchQueryImported(a0: uint64; a1: int32; a2: int32;
                                      a3: bool; a4: int32; a5: int32; a6: int32;
                                      a7: int32): bool {.
    importc: "nev:plugins/text-editor.set-search-query".}
proc setSearchQuery*(editor: TextEditor; query: WitString; escapeRegex: bool;
                     prefix: WitString; suffix: WitString): bool {.nodestroy.} =
  ## Set the search query to 'query'. If 'escape-regex' is true the the 'query' string is escaped so special characters
  ## are searched for literally. 'prefix' and 'suffix' are appended to the string after escaping.
  result = default(bool)
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: bool = default(bool)
    arg4: int32 = default(int32)
    arg5: int32 = default(int32)
    arg6: int32 = default(int32)
    arg7: int32 = default(int32)
  arg0 = editor.id
  if query.len > 0:
    arg1 = cast[int32](query[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](query.len)
  arg3 = escapeRegex
  if prefix.len > 0:
    arg4 = cast[int32](prefix[0].addr)
  else:
    arg4 = 0.int32
  arg5 = cast[int32](prefix.len)
  if suffix.len > 0:
    arg6 = cast[int32](suffix[0].addr)
  else:
    arg6 = 0.int32
  arg7 = cast[int32](suffix.len)
  let res = textEditorSetSearchQueryImported(arg0, arg1, arg2, arg3, arg4, arg5,
      arg6, arg7)
  result = res.bool

proc textEditorGetSearchQueryImported(a0: uint64; a1: int32): void {.
    importc: "nev:plugins/text-editor.get-search-query".}
proc getSearchQuery*(editor: TextEditor): WitString {.nodestroy.} =
  ## Returns the current search query.
  result = default(WitString)
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorGetSearchQueryImported(arg0, cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorApplyMoveImported(a0: uint64; a1: int32; a2: int32; a3: int32;
                                 a4: int32; a5: int32; a6: int32; a7: int32;
                                 a8: bool; a9: bool; a10: int32): void {.
    importc: "nev:plugins/text-editor.apply-move".}
proc applyMove*(editor: TextEditor; selection: Selection; move: WitString;
                count: int32; wrap: bool; includeEol: bool): WitList[Selection] {.
    nodestroy.} =
  ## Apply a move operation to the selection and return the new selection(s).
  ## The move is a string that specifies the movement (e.g., "word", "line-end").
  ## count specifies how many times to repeat the move, wrap controls whether to wrap around the document.
  result = default(WitList[Selection])
  var
    retArea: array[48, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: int32 = default(int32)
    arg4: int32 = default(int32)
    arg5: int32 = default(int32)
    arg6: int32 = default(int32)
    arg7: int32 = default(int32)
    arg8: bool = default(bool)
    arg9: bool = default(bool)
  arg0 = editor.id
  arg1 = selection.first.line
  arg2 = selection.first.column
  arg3 = selection.last.line
  arg4 = selection.last.column
  if move.len > 0:
    arg5 = cast[int32](move[0].addr)
  else:
    arg5 = 0.int32
  arg6 = cast[int32](move.len)
  arg7 = count
  arg8 = wrap
  arg9 = includeEol
  textEditorApplyMoveImported(arg0, arg1, arg2, arg3, arg4, arg5, arg6, arg7,
                              arg8, arg9, cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorMultiMoveImported(a0: uint64; a1: int32; a2: int32; a3: int32;
                                 a4: int32; a5: int32; a6: bool; a7: bool;
                                 a8: int32): void {.
    importc: "nev:plugins/text-editor.multi-move".}
proc multiMove*(editor: TextEditor; selections: WitList[Selection];
                move: WitString; count: int32; wrap: bool; includeEol: bool): WitList[
    Selection] {.nodestroy.} =
  ## Apply a move operation to multiple selections at once.
  result = default(WitList[Selection])
  var
    retArea: array[40, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: int32 = default(int32)
    arg4: int32 = default(int32)
    arg5: int32 = default(int32)
    arg6: bool = default(bool)
    arg7: bool = default(bool)
  arg0 = editor.id
  if selections.len > 0:
    arg1 = cast[int32](selections[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](selections.len)
  if move.len > 0:
    arg3 = cast[int32](move[0].addr)
  else:
    arg3 = 0.int32
  arg4 = cast[int32](move.len)
  arg5 = count
  arg6 = wrap
  arg7 = includeEol
  textEditorMultiMoveImported(arg0, arg1, arg2, arg3, arg4, arg5, arg6, arg7,
                              cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorSetSelectionImported(a0: uint64; a1: int32; a2: int32; a3: int32;
                                    a4: int32): void {.
    importc: "nev:plugins/text-editor.set-selection".}
proc setSelection*(editor: TextEditor; s: Selection): void {.nodestroy.} =
  ## Sets the given selection as the only selection for the given editor.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: int32 = default(int32)
    arg4: int32 = default(int32)
  arg0 = editor.id
  arg1 = s.first.line
  arg2 = s.first.column
  arg3 = s.last.line
  arg4 = s.last.column
  textEditorSetSelectionImported(arg0, arg1, arg2, arg3, arg4)

proc textEditorSetSelectionsImported(a0: uint64; a1: int32; a2: int32): void {.
    importc: "nev:plugins/text-editor.set-selections".}
proc setSelections*(editor: TextEditor; s: WitList[Selection]): void {.nodestroy.} =
  ## Sets the selections for the given editor.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
  arg0 = editor.id
  if s.len > 0:
    arg1 = cast[int32](s[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](s.len)
  textEditorSetSelectionsImported(arg0, arg1, arg2)

proc textEditorGetSelectionImported(a0: uint64; a1: int32): void {.
    importc: "nev:plugins/text-editor.get-selection".}
proc getSelection*(editor: TextEditor): Selection {.nodestroy.} =
  ## Returns the last selection of the given editor.
  result = default(Selection)
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorGetSelectionImported(arg0, cast[int32](retArea[0].addr))
  result.first.line = convert(cast[ptr int32](retArea[0].addr)[], int32)
  result.first.column = convert(cast[ptr int32](retArea[4].addr)[], int32)
  result.last.line = convert(cast[ptr int32](retArea[8].addr)[], int32)
  result.last.column = convert(cast[ptr int32](retArea[12].addr)[], int32)

proc textEditorGetSelectionsImported(a0: uint64; a1: int32): void {.
    importc: "nev:plugins/text-editor.get-selections".}
proc getSelections*(editor: TextEditor): WitList[Selection] {.nodestroy.} =
  ## Returns the selections of the given editor.
  result = default(WitList[Selection])
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
  arg0 = editor.id
  textEditorGetSelectionsImported(arg0, cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorLineLengthImported(a0: uint64; a1: int32): int32 {.
    importc: "nev:plugins/text-editor.line-length".}
proc lineLength*(editor: TextEditor; line: int32): int32 {.nodestroy.} =
  ## Return the length of the given line (0 based)
  result = default(int32)
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
  arg0 = editor.id
  arg1 = line
  let res = textEditorLineLengthImported(arg0, arg1)
  result = convert(res, int32)

proc textEditorGetSettingRawImported(a0: uint64; a1: int32; a2: int32; a3: int32): void {.
    importc: "nev:plugins/text-editor.get-setting-raw".}
proc getSettingRaw*(editor: TextEditor; name: WitString): WitString {.nodestroy.} =
  ## Returns the value of the setting with the given path, encoded as JSON.
  result = default(WitString)
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
  arg0 = editor.id
  if name.len > 0:
    arg1 = cast[int32](name[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](name.len)
  textEditorGetSettingRawImported(arg0, arg1, arg2,
                                  cast[int32](retArea[0].addr))
  result = ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorSetSettingRawImported(a0: uint64; a1: int32; a2: int32;
                                     a3: int32; a4: int32): void {.
    importc: "nev:plugins/text-editor.set-setting-raw".}
proc setSettingRaw*(editor: TextEditor; name: WitString; value: WitString): void {.
    nodestroy.} =
  ## Set the value of the setting with the given path. The value must be encoded as JSON.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: int32 = default(int32)
    arg4: int32 = default(int32)
  arg0 = editor.id
  if name.len > 0:
    arg1 = cast[int32](name[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](name.len)
  if value.len > 0:
    arg3 = cast[int32](value[0].addr)
  else:
    arg3 = 0.int32
  arg4 = cast[int32](value.len)
  textEditorSetSettingRawImported(arg0, arg1, arg2, arg3, arg4)

proc textEditorEvaluateExpressionsImported(a0: uint64; a1: int32; a2: int32;
    a3: bool; a4: int32; a5: int32; a6: int32; a7: int32; a8: bool): void {.
    importc: "nev:plugins/text-editor.evaluate-expressions".}
proc evaluateExpressions*(editor: TextEditor; selections: WitList[Selection];
                          inclusive: bool; prefix: WitString; suffix: WitString;
                          addSelectionIndex: bool): void {.nodestroy.} =
  ## Evaluates the selected text as expressions and replaces them with the result.
  ## prefix and suffix are added around each selection before evaluating.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: bool = default(bool)
    arg4: int32 = default(int32)
    arg5: int32 = default(int32)
    arg6: int32 = default(int32)
    arg7: int32 = default(int32)
    arg8: bool = default(bool)
  arg0 = editor.id
  if selections.len > 0:
    arg1 = cast[int32](selections[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](selections.len)
  arg3 = inclusive
  if prefix.len > 0:
    arg4 = cast[int32](prefix[0].addr)
  else:
    arg4 = 0.int32
  arg5 = cast[int32](prefix.len)
  if suffix.len > 0:
    arg6 = cast[int32](suffix[0].addr)
  else:
    arg6 = 0.int32
  arg7 = cast[int32](suffix.len)
  arg8 = addSelectionIndex
  textEditorEvaluateExpressionsImported(arg0, arg1, arg2, arg3, arg4, arg5,
                                        arg6, arg7, arg8)

proc textEditorIndentImported(a0: uint64; a1: int32): void {.
    importc: "nev:plugins/text-editor.indent".}
proc indent*(editor: TextEditor; delta: int32): void {.nodestroy.} =
  ## Indent or unindent the selected lines by the given delta (positive = indent, negative = unindent).
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
  arg0 = editor.id
  arg1 = delta
  textEditorIndentImported(arg0, arg1)

proc textEditorGetCommandCountImported(a0: uint64): int32 {.
    importc: "nev:plugins/text-editor.get-command-count".}
proc getCommandCount*(editor: TextEditor): int32 {.nodestroy.} =
  ## Returns the current command count (used for repeat prefix like "3w").
  result = default(int32)
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  let res = textEditorGetCommandCountImported(arg0)
  result = convert(res, int32)

proc textEditorSetCursorScrollOffsetImported(a0: uint64; a1: int32; a2: int32;
    a3: float32): void {.importc: "nev:plugins/text-editor.set-cursor-scroll-offset".}
proc setCursorScrollOffset*(editor: TextEditor; cursor: Cursor;
                            scrollOffset: float32): void {.nodestroy.} =
  ## Sets the vertical scroll offset for a specific cursor position.
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: float32 = default(float32)
  arg0 = editor.id
  arg1 = cursor.line
  arg2 = cursor.column
  arg3 = scrollOffset
  textEditorSetCursorScrollOffsetImported(arg0, arg1, arg2, arg3)

proc textEditorGetVisibleLineCountImported(a0: uint64): int32 {.
    importc: "nev:plugins/text-editor.get-visible-line-count".}
proc getVisibleLineCount*(editor: TextEditor): int32 {.nodestroy.} =
  ## Returns the number of lines that fit on the current screen size for this editor.
  result = default(int32)
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  let res = textEditorGetVisibleLineCountImported(arg0)
  result = convert(res, int32)

proc textEditorCreateAnchorsImported(a0: uint64; a1: int32; a2: int32; a3: int32): void {.
    importc: "nev:plugins/text-editor.create-anchors".}
proc createAnchors*(editor: TextEditor; selections: WitList[Selection]): WitList[
    (Anchor, Anchor)] {.nodestroy.} =
  ## Creates anchors at the start and end of each selection. Anchors track a position in the document
  ## even as text is inserted or deleted before them, allowing for persistent selections.
  result = default(WitList[(Anchor, Anchor)])
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
  arg0 = editor.id
  if selections.len > 0:
    arg1 = cast[int32](selections[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](selections.len)
  textEditorCreateAnchorsImported(arg0, arg1, arg2,
                                  cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorResolveAnchorsImported(a0: uint64; a1: int32; a2: int32;
                                      a3: int32): void {.
    importc: "nev:plugins/text-editor.resolve-anchors".}
proc resolveAnchors*(editor: TextEditor; anchors: WitList[(Anchor, Anchor)]): WitList[
    Selection] {.nodestroy.} =
  ## Resolves anchors back to selections using the current document state.
  result = default(WitList[Selection])
  var
    retArea: array[16, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
  arg0 = editor.id
  if anchors.len > 0:
    arg1 = cast[int32](anchors[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](anchors.len)
  textEditorResolveAnchorsImported(arg0, arg1, arg2,
                                   cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorAddOverlayImported(a0: uint64; a1: int32; a2: int32; a3: int32;
                                  a4: int32; a5: int32; a6: int32; a7: int64;
                                  a8: int32; a9: int32; a10: int8; a11: int64;
                                  a12: int8): void {.
    importc: "nev:plugins/text-editor.add-overlay".}
proc addOverlay*(editor: TextEditor; selections: Selection; text: WitString;
                 id: int64; scope: WitString; bias: Bias; renderId: int64;
                 location: OverlayRenderLocation): void {.nodestroy.} =
  var
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: int32 = default(int32)
    arg4: int32 = default(int32)
    arg5: int32 = default(int32)
    arg6: int32 = default(int32)
    arg7: int64 = default(int64)
    arg8: int32 = default(int32)
    arg9: int32 = default(int32)
    arg10: int8 = default(int8)
    arg11: int64 = default(int64)
    arg12: int8 = default(int8)
  arg0 = editor.id
  arg1 = selections.first.line
  arg2 = selections.first.column
  arg3 = selections.last.line
  arg4 = selections.last.column
  if text.len > 0:
    arg5 = cast[int32](text[0].addr)
  else:
    arg5 = 0.int32
  arg6 = cast[int32](text.len)
  arg7 = id
  if scope.len > 0:
    arg8 = cast[int32](scope[0].addr)
  else:
    arg8 = 0.int32
  arg9 = cast[int32](scope.len)
  arg10 = cast[int8](bias)
  arg11 = renderId
  arg12 = cast[int8](location)
  textEditorAddOverlayImported(arg0, arg1, arg2, arg3, arg4, arg5, arg6, arg7,
                               arg8, arg9, arg10, arg11, arg12)

proc textEditorClearOverlaysImported(a0: uint64; a1: int64): void {.
    importc: "nev:plugins/text-editor.clear-overlays".}
proc clearOverlays*(editor: TextEditor; id: int64): void {.nodestroy.} =
  var
    arg0: uint64 = default(uint64)
    arg1: int64 = default(int64)
  arg0 = editor.id
  arg1 = id
  textEditorClearOverlaysImported(arg0, arg1)

proc textEditorAllocateOverlayIdImported(a0: uint64): int64 {.
    importc: "nev:plugins/text-editor.allocate-overlay-id".}
proc allocateOverlayId*(editor: TextEditor): int64 {.nodestroy.} =
  result = default(int64)
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  let res = textEditorAllocateOverlayIdImported(arg0)
  result = convert(res, int64)

proc textEditorReleaseOverlayIdImported(a0: uint64; a1: int64): void {.
    importc: "nev:plugins/text-editor.release-overlay-id".}
proc releaseOverlayId*(editor: TextEditor; id: int64): void {.nodestroy.} =
  var
    arg0: uint64 = default(uint64)
    arg1: int64 = default(int64)
  arg0 = editor.id
  arg1 = id
  textEditorReleaseOverlayIdImported(arg0, arg1)

proc textEditorAddCustomRenderCallbackImported(a0: uint64; a1: uint32;
    a2: uint32): int64 {.importc: "nev:plugins/text-editor.add-custom-render-callback".}
proc addCustomRenderCallback*(editor: TextEditor; fun: uint32; data: uint32): int64 {.
    nodestroy.} =
  ## Sets the callback which will be called when rendering text overlays with a renderId.
  ## Returns the renderId which can be used in add-overlay.
  ## 'fun' is a pointer to a function with signature func(id: s32, data: u32). Data is an arbitrary number
  ## which will be passed to the callback unchanged. It can be used as e.g. a pointer to some data.
  result = default(int64)
  var
    arg0: uint64 = default(uint64)
    arg1: uint32 = default(uint32)
    arg2: uint32 = default(uint32)
  arg0 = editor.id
  arg1 = fun
  arg2 = data
  let res = textEditorAddCustomRenderCallbackImported(arg0, arg1, arg2)
  result = convert(res, int64)

proc textEditorRemoveCustomRenderCallbackImported(a0: uint64; a1: int64): void {.
    importc: "nev:plugins/text-editor.remove-custom-render-callback".}
proc removeCustomRenderCallback*(editor: TextEditor; cb: int64): void {.
    nodestroy.} =
  var
    arg0: uint64 = default(uint64)
    arg1: int64 = default(int64)
  arg0 = editor.id
  arg1 = cb
  textEditorRemoveCustomRenderCallbackImported(arg0, arg1)

proc textEditorEditImported(a0: uint64; a1: int32; a2: int32; a3: int32;
                            a4: int32; a5: bool; a6: int32): void {.
    importc: "nev:plugins/text-editor.edit".}
proc edit*(editor: TextEditor; selections: WitList[Selection];
           contents: WitList[WitString]; inclusive: bool): WitList[Selection] {.
    nodestroy.} =
  ## Edits the document by replacing the selections with the given contents.
  ## Returns the new selections after the edit.
  result = default(WitList[Selection])
  var
    retArea: array[32, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8,
                                 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
    arg0: uint64 = default(uint64)
    arg1: int32 = default(int32)
    arg2: int32 = default(int32)
    arg3: int32 = default(int32)
    arg4: int32 = default(int32)
    arg5: bool = default(bool)
  arg0 = editor.id
  if selections.len > 0:
    arg1 = cast[int32](selections[0].addr)
  else:
    arg1 = 0.int32
  arg2 = cast[int32](selections.len)
  if contents.len > 0:
    arg3 = cast[int32](contents[0].addr)
  else:
    arg3 = 0.int32
  arg4 = cast[int32](contents.len)
  arg5 = inclusive
  textEditorEditImported(arg0, arg1, arg2, arg3, arg4, arg5,
                         cast[int32](retArea[0].addr))
  result = wl(cast[ptr typeof(result[0])](cast[ptr int32](retArea[0].addr)[]),
              cast[ptr int32](retArea[4].addr)[])

proc textEditorDefineMoveImported(a0: int32; a1: int32; a2: uint32; a3: uint32): void {.
    importc: "nev:plugins/text-editor.define-move".}
proc defineMove*(move: WitString; fun: uint32; data: uint32): void {.nodestroy.} =
  ## Defines a custom move operation. The callback receives the rope, current selections,
  ## count, and includeEol flag, and returns the new selections.
  var
    arg0: int32 = default(int32)
    arg1: int32 = default(int32)
    arg2: uint32 = default(uint32)
    arg3: uint32 = default(uint32)
  if move.len > 0:
    arg0 = cast[int32](move[0].addr)
  else:
    arg0 = 0.int32
  arg1 = cast[int32](move.len)
  arg2 = fun
  arg3 = data
  textEditorDefineMoveImported(arg0, arg1, arg2, arg3)

proc textEditorContentImported(a0: uint64): int32 {.
    importc: "nev:plugins/text-editor.content".}
proc content*(editor: TextEditor): Rope {.nodestroy.} =
  ## Returns the rope containing the current content of the text editors document.
  ## This rope is not automatically kept up to date when the document changes, but
  ## represents the content at the point in time this is called instead. Keeping ropes
  ## around should not have significant memory overhead because ropes share data under the hood.
  result = default(Rope)
  var arg0: uint64 = default(uint64)
  arg0 = editor.id
  let res = textEditorContentImported(arg0)
  result.handle = res + 1
