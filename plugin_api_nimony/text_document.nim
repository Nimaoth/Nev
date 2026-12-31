import wit_types
import types

proc textDocumentContentImported(document: uint64): int32 {.
    importc: "nev:plugins/text-document.content".}

proc content*(document: TextDocument): Rope =
  result = Rope(handle: 0)
  let handle = textDocumentContentImported(document.id)
  result.handle = handle + 1

proc textDocumentPathImported(document: uint64; retArea: int32) {.
    importc: "nev:plugins/text-document.path".}

proc path*(document: TextDocument): WitString =
  var
    retArea: array[8, uint8] = [0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8, 0'u8]
  textDocumentPathImported(document.id, cast[int32](retArea[0].addr))
  ws(cast[ptr char](cast[ptr int32](retArea[0].addr)[]),
     cast[ptr int32](retArea[4].addr)[])
