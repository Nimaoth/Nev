#use treesitter_component event_service language_server_component input_handler move_component theme
import std/[strformat, strutils, os, sets, tables, options, json]
import misc/[delayed_task, id, custom_logger, util, custom_async, timer, async_process, event, response,
  rope_utils, arena, array_view, array_set, myjsonutils]
import language_server
import nimsumtree/[arc, rope]
import service, event_service, document_editor, document, config_provider, vfs, vfs_service
import treesitter/[treesitter_type_conv]
import scripting_api except DocumentEditor, TextDocumentEditor, AstDocumentEditor

const currentSourcePath2 = currentSourcePath()
include module_base

type
  CTagsDefinition = object
    name: string
    path: string
    kind: SymbolType
    kindRaw: string
    address: int
    line: int
    language: string
    signature: string

  CTagsFile = object
    path: string
    updateTask: DelayedTask
    files: HashSet[string]

  CTagsSymbols = object
    sourceFile: string
    definitions: seq[CTagsDefinition]
    completions: seq[language_server.CompletionItem]
    symbols: seq[Symbol]
    symbolsRaw: seq[WorkspaceSymbolRaw]
    moduleCompletions: seq[language_server.CompletionItem]

  LanguageServerCTags* = ref object of LanguageServer
    services: Services
    config: ConfigStore
    documents: DocumentEditorService
    eventBus: EventService
    vfs: VFS
    commandHistory*: seq[string]

    importMap: Table[string, HashSet[string]]    # Map from import name to file paths
    files: Table[string, CTagsSymbols]  # Code file path to parsed ctags
    ctags: Table[string, CTagsFile]    # CTags file path to parsed ctags
    fileToCTags: Table[string, string] # Code file path to ctags file path
    workspaceSymbols: seq[Symbol]

    parsing: bool = false
    fileLoadQueue: seq[tuple[path: string, content: string]]

proc newLanguageServerCTags*(services: Services): LanguageServerCTags {.modrtl, gcsafe, raises: [].}
proc getLanguageServerCTags*(): LanguageServerCTags {.modrtl, gcsafe, raises: [].}

when implModule:
  import std/sugar
  import language_server_component, config_component, move_component, text_component, treesitter_component, language_component

  {.push warning[Deprecated]:off.}
  import std/[threadpool]
  {.pop.}

  proc c_malloc*(size: csize_t): pointer {.importc: "malloc", header: "<stdlib.h>".}
  proc c_calloc*(nmemb, size: csize_t): pointer {.importc: "calloc", header: "<stdlib.h>".}
  proc c_free*(p: pointer) {.importc: "free", header: "<stdlib.h>".}
  proc c_realloc*(p: pointer, newsize: csize_t): pointer {.importc: "realloc", header: "<stdlib.h>".}

  var abc = c_malloc(1)
  c_free(abc)
  abc = c_calloc(1, 1)
  abc = c_realloc(abc, 2)

  logCategory "language_server_ctags"

  proc getDefinitions(self: LanguageServerCTags, doc: Document, location: Cursor): Future[seq[Definition]] {.async.} =
    let moves = doc.getMoveComponent().getOr:
      return @[]
    let text = doc.getTextComponent().getOr:
      return @[]

    let s = moves.applyMove(location.toSelection.toRange, "language-word")
    let wordText = text.content(s)
    var res: seq[Definition]
    for file in self.files.values:
      for def in file.symbols:
        if (def.name.len > 0 and def.name == wordText) or (def.name == wordText):
          res.add Definition(
            location: def.location,
            filename: if def.filename.len > 0: def.filename else: $def.filename)
    return res

  proc ctagsGetDefinition*(self: LanguageServer, filename: string, location: Cursor): Future[seq[Definition]] {.async.} =
    let self = self.LanguageServerCTags
    if self.documents.getDocumentByPath(filename).getSome(doc):
      return await self.getDefinitions(doc, location)
    return @[]

  proc ctagsGetDeclaration*(self: LanguageServer, filename: string, location: Cursor): Future[seq[Definition]] {.async.} =
    let self = self.LanguageServerCTags
    if self.documents.getDocumentByPath(filename).getSome(doc):
      return await self.getDefinitions(doc, location)
    return @[]

  proc ctagsGetImplementation*(self: LanguageServer, filename: string, location: Cursor): Future[seq[Definition]] {.async.} =
    let self = self.LanguageServerCTags
    if self.documents.getDocumentByPath(filename).getSome(doc):
      return await self.getDefinitions(doc, location)
    return @[]

  proc ctagsGetTypeDefinition*(self: LanguageServer, filename: string, location: Cursor): Future[seq[Definition]] {.async.} =
    let self = self.LanguageServerCTags
    if self.documents.getDocumentByPath(filename).getSome(doc):
      return await self.getDefinitions(doc, location)
    return @[]

  proc ctagsGetReferences*(self: LanguageServer, filename: string, location: Cursor): Future[seq[Definition]] {.async.} =
    let self = self.LanguageServerCTags
    if self.documents.getDocumentByPath(filename).getSome(doc):
      return await self.getDefinitions(doc, location)
    return @[]

  proc ctagsGetSymbols*(self: LanguageServer, filename: string): Future[seq[Symbol]] {.async.} =
    let self = self.LanguageServerCTags
    if filename in self.files:
      return self.files[filename].symbols

    return @[]

  proc ctagsGetWorkspaceSymbols*(self: LanguageServer, filename: string, query: string): Future[seq[Symbol]] {.async.} =
    let self = self.LanguageServerCTags
    var total: int = 0
    for file in self.files.values:
      total += file.symbols.len
    var allSymbols: seq[Symbol] = newSeqOfCap[language_server.Symbol](total)
    for file in self.files.values:
      allSymbols.add file.symbols
    return allSymbols

  proc ctagsGetWorkspaceSymbolsRaw(self: LanguageServer, filename: string, query: string): Future[seq[language_server.WorkspaceSymbolRaw]] {.async.} =
    let self = self.LanguageServerCTags
    var total: int = 0
    for file in self.files.values:
      total += file.symbols.len
    var allSymbols: seq[language_server.WorkspaceSymbolRaw] = newSeqOfCap[language_server.WorkspaceSymbolRaw](total)
    for file in self.files.values:
      allSymbols.add file.symbolsRaw
    return allSymbols

  proc ctagsGetHover*(self: LanguageServer, filename: string, location: Cursor): Future[Option[string]] {.async.} =
    let self = self.LanguageServerCTags
    var res = ""
    if self.documents.getDocumentByPath(filename).getSome(doc):
      let moves = doc.getMoveComponent().getOr:
        return
      let text = doc.getTextComponent().getOr:
        return

      let s = moves.applyMove(location.toSelection.toRange, "language-word")
      let funcText = text.content(s)

      for file in self.files.values:
        for def in file.definitions:
          if funcText == def.name:
            if res.len > 0:
              res.add "\n"
            res.add &"{def.kindRaw} {def.signature} - {def.path}"

    if res.len > 0:
      return res.some
    else:
      return string.none

  proc ctagsGetSignatureHelp*(self: LanguageServer, filename: string, location: Cursor): Future[Response[seq[language_server.SignatureHelpResponse]]] {.async.} =
    let self = self.LanguageServerCTags
    var res = newSeq[language_server.SignatureInformation]()
    if self.documents.getDocumentByPath(filename).getSome(doc):
      let config = doc.getConfigComponent().getOr:
        return
      let moves = doc.getMoveComponent().getOr:
        return
      let text = doc.getTextComponent().getOr:
        return


      let move = config.get("lsp.ctags.callee-move", "(ts 'call.func') (last) (inclusive)")
      let s = moves.applyMove(@[location.toSelection.toRange], move)
      if s.len == 0:
        return
      let funcText = text.content(s[0])

      for file in self.files.values:
        for def in file.definitions:
          if def.signature.len > 0 and (funcText == def.name or funcText.endsWith("." & def.name)):
            res.add language_server.SignatureInformation(
              label: def.signature,
              parameters: @[language_server.ParameterInformation(label: newJString(def.signature))]
            )

    return @[language_server.SignatureHelpResponse(
      signatures: res,
    )].success

  proc getImportedFilesThread(args: tuple[syntaxMap: ptr SyntaxMapSnapshot, query: TSQuery]): seq[string] =
    let text = args.syntaxMap.rope
    let endPoint = text.endPoint
    var arena = initArena()
    for match in args.query.matches(args.syntaxMap.layers[0].tree.root, tsRange(tsPoint(0, 0), tsPoint(endPoint.row.int, endPoint.column.int)), arena):
      for capture in match.captures:
        var sel = capture.node.getRange().toRange
        if capture.name == "import":
          result.add $text[sel]

  proc getImportedFiles*(treesitter: TreesitterComponent, text: TextComponent): Future[Option[seq[string]]] {.async.} =
    result = seq[string].none
    let tree = treesitter.syntaxMap.tsTree
    if tree.isNil:
      return

    let query = await treesitter.query("imports")
    if query.isNone or treesitter.syntaxMap.tsTree.isNil or treesitter.syntaxMap.snapshot.layers.len == 0:
      return

    let endPoint = text.content.endPoint

    var snapshot = treesitter.syntaxMap.snapshot
    let flowVar = threadpool.spawn getImportedFilesThread (syntaxMap: snapshot.addr, query: query.get)
    while not flowVar.isReady:
      await sleepAsync(2.milliseconds)

    snapshot.use() # use after await to force it into the environment
    return some(^flowVar)

  proc ctagsGetCompletions*(self: LanguageServer, filename: string, location: Cursor): Future[Response[language_server.CompletionList]] {.async.} =
    let self = self.LanguageServerCTags

    var t = startTimer()
    var total: int = 0
    for file in self.files.values:
      total += file.symbols.len

    template maybeSleep(): untyped =
      if t.elapsed.ms > 3:
        try:
          await sleepAsync(5.milliseconds)
          t = startTimer()
        except:
          discard

    maybeSleep()

    var completionText = ""
    var importedFiles = seq[string].none
    if self.documents.getDocumentByPath(filename).getSome(doc):
      let moves = doc.getMoveComponent().getOr:
        return
      let text = doc.getTextComponent().getOr:
        return
      let ts = doc.getTreesitterComponent().getOr:
        return

      let s = moves.applyMove(location.toSelection.toRange, "language-word")
      let config = doc.getConfigComponent().getOr:
        return

      completionText = text.content(s)
      let tsImportedFiles = await getImportedFiles(ts, text)
      if tsImportedFiles.isSome:
        importedFiles = tsImportedFiles
        try:
          for autoImport in config.get("lsp.ctags.auto-imports", newSeq[string]()):
            importedFiles.get.add autoImport
        except CatchableError:
          discard

    var importedFilePaths = initHashSet[string]()
    if importedFiles.isSome:
      importedFilePaths.incl filename
      for f in importedFiles.get:
        self.importMap.withValue(f, paths):
          for path in paths[]:
            importedFilePaths.incl path

    maybeSleep()
    var res: seq[CompletionItem] = newSeqOfCap[language_server.CompletionItem](total)
    let paths = collect:
      for k in self.files.keys:
        k
    for path in paths:
      maybeSleep()
      if path notin self.files:
        continue
      var file = self.files[path].addr

      res.add file.moduleCompletions
      if importedFilePaths.len > 0 and not importedFilePaths.contains(path):
        continue

      var k = 100
      var i = 0
      while i < file.completions.len:
        dec k
        if k == 0:
          maybeSleep()
          if path notin self.files:
            break
          file = self.files[path].addr
          if i >= file.completions.len:
            break
          k = 100
        res.add file.completions[i]
        inc i

    result = language_server.CompletionList().success
    swap(res, result.result.items) # Avoid copying, can be large

  proc newLanguageServerCTags*(services: Services): LanguageServerCTags =
    result = new LanguageServerCTags
    result.name = "ctags"
    result.services = services
    result.documents = services.getServiceChecked(DocumentEditorService)
    result.vfs = services.getServiceChecked(VFSService).vfs
    result.config = services.getServiceChecked(ConfigService).runtime
    result.eventBus = services.getServiceChecked(EventService)
    result.refetchWorkspaceSymbolsOnQueryChange = false
    result.capabilities.completionProvider = language_server.CompletionOptions().some

    result.getSymbolsImpl = ctagsGetSymbols
    result.getDefinitionImpl = ctagsGetDefinition
    result.getDeclarationImpl = ctagsGetDeclaration
    result.getImplementationImpl = ctagsGetImplementation
    result.getTypeDefinitionImpl = ctagsGetTypeDefinition
    result.getReferencesImpl = ctagsGetReferences
    result.getWorkspaceSymbolsImpl = ctagsGetWorkspaceSymbols
    result.getWorkspaceSymbolsRawImpl = ctagsGetWorkspaceSymbolsRaw
    result.getCompletionsImpl = ctagsGetCompletions
    result.getHoverImpl = ctagsGetHover
    result.getSignatureHelpImpl = ctagsGetSignatureHelp

  proc toSymbolType(str: string): SymbolType =
    case str
    of "type": return SymbolType.Class
    of "proc", "func", "method", "template", "macro", "iterator", "converter": return SymbolType.Function
    of "module": return SymbolType.Module
    of "var", "const", "let": return SymbolType.Variable
    else:
      log lvlWarn, &"Unknown symbol type '{str}'"
      return SymbolType.Unknown

  proc toLspSymbolKind(symbolKind: SymbolType): SymbolKind =
    try:
      return SymbolKind(symbolKind.ord)
    except:
      return SymbolKind.Class

  proc parseCTags(self: LanguageServerCTags) {.async.} =
    if self.parsing:
      return
    self.parsing = true
    defer:
      self.parsing = false

    while true:
      if self.fileLoadQueue.len == 0:
        return

      let path = self.fileLoadQueue[0].path
      var content = ""
      swap(content, self.fileLoadQueue[0].content) # Swap to avoid copying large string
      self.fileLoadQueue.removeShift(0)

      try:
        var lastLine = ""
        var t = startTimer()
        var seenFiles = initHashSet[string]()

        # Clear previous values
        for f in self.ctags[path].files:
          self.files[f] = CTagsSymbols(sourceFile: path)

        var total = 0
        for line in content.splitLines:
          if line.startsWith("!_"):
            continue

          if line == lastLine:
            continue
          lastLine = line

          var i = 0
          proc nextPart(line: string, i: var int): string =
            let k = line.find('\t', i)
            let oldI = i
            if k == -1:
              i = line.len
              line[oldI..^1]
            else:
              i = k + 1
              line[oldI..<k]

          var def = CTagsDefinition()
          def.name = nextPart(line, i)
          let nativePath = nextPart(line, i)
          def.path = "local://" // nativePath.normalizeNativePath()
          let address = nextPart(line, i)
          if address.endsWith(";\""):
            while i < line.len:
              let part = nextPart(line, i)
              let k = part.find(':')
              if k != -1:
                let key = part[0..<k]
                let value = part[(k + 1)..^1]
                case key
                of "kind":
                  def.kindRaw = value
                  def.kind = value.toSymbolType()
                of "line":
                  def.line = value.parseInt.catch(0)
                of "signature":
                  def.signature = value
                of "language":
                  def.language = value.toLowerAscii
                else:
                  log lvlWarn, &"Unknown key '{part}'"
                  continue
              else:
                log lvlWarn, &"Invalid part '{part}'"
                continue

          let cursor = (def.line - 1, 0)
          if def.name != "":
            # Clear all symbols for the file of this symbol the first time we see a symbol for this file
            if def.path notin seenFiles:
              self.files[def.path] = CTagsSymbols(sourceFile: path)
              seenFiles.incl def.path
              let name = def.path.splitFile.name
              if name in self.importMap:
                self.importMap[name].incl def.path
              else:
                self.importMap[name] = [def.path].toHashSet

            self.files.withValue(def.path, s):
              total.inc()
              s[].symbols.add Symbol(
                location: cursor,
                name: def.name,
                symbolType: def.kind,
                filename: def.path,
              )
              let pos = Position(line: cursor[0], character: cursor[1])
              s[].symbolsRaw.add WorkspaceSymbolRaw(
                symbol: WorkspaceSymbol(
                  name: def.name,
                  kind: def.kind.toLspSymbolKind,
                  location: WorkspaceLocationVariant(node: Location(uri: def.path, `range`: language_server.Range(start: pos, `end`: pos)).toJson),
                ),
                path: def.path,
                location: cursor.some,
              )
              s[].definitions.add def

              let edit = language_server.LspTextEdit(
                `range`: language_server.Range(
                  start: language_server.Position(line: -1, character: -1),
                  `end`: language_server.Position(line: -1, character: -1),
                ),
                newText: def.name,
              )
              let detail = if def.signature.len > 0: def.signature else: def.kindRaw
              let completion = CompletionItem(
                kind: language_server.CompletionKind.Text,
                label: def.name,
                detail: detail.some,
                documentation: language_server.init(language_server.CompletionItemDocumentationVariant, def.path).some,
                insertTextFormat: InsertTextFormat.PlainText.some,
                textEdit: language_server.init(language_server.CompletionItemTextEditVariant, edit).some,
              )
              case def.kind
              of SymbolType.File, SymbolType.Module, SymbolType.Namespace, SymbolType.Package:
                s[].moduleCompletions.add completion
              else:
                s[].completions.add completion

          if t.elapsed.ms > 10:
            try:
              await sleepAsync(1.milliseconds)
              t = startTimer()
            except:
              discard

        log lvlInfo, &"Loaded {total} symbols for {seenFiles.len} files from '{path}'"
        self.ctags[path].files = seenFiles

      except CatchableError as e:
        log lvlWarn, &"Failed to read ctags file '{path}': {e.msg}"

  proc loadCTags(self: LanguageServerCTags, path: sink string, content: sink string) =
    self.fileLoadQueue.incl (path.ensureMove, content.ensureMove)
    if not self.parsing:
      asyncSpawn self.parseCTags()

  proc loadCTagsFile(self: LanguageServerCTags, path: string) {.async: (raises: []).} =
    try:
      var f = await self.vfs.read(path)
      self.loadCTags(path, f.ensureMove)
    except CatchableError as e:
      log lvlWarn, &"Failed to load ctags from file using command: '{path}': {e.msg}"

  proc loadCTagsCommand(self: LanguageServerCTags, languageId: string, path: string) {.async.} =
    try:
      let args = @["-f", "-", "-p", self.vfs.localize(path)]
      let ctagsGeneratorPath = self.config.get(&"lang.{languageId}.lsp.ctags.generator", "ctags")
      let ctagsGeneratorPathLocal = self.vfs.localize(ctagsGeneratorPath)
      var output = runProcessAsyncOutput(ctagsGeneratorPathLocal, args, maxLines=100000).await.output
      self.ctags[path] = CTagsFile(path: path)
      self.loadCTags(path, output.ensureMove)
    except CatchableError as e:
      log lvlWarn, &"Failed to load ctags from file using command: '{path}': {e.msg}"

  proc updateCTagFile(self: LanguageServerCTags, path: string) {.async.} =
    try:
      var f = await self.vfs.read(path)

      if path notin self.ctags:
        discard self.vfs.watch(path, proc(events: seq[PathEvent]) =
          if path in self.ctags and self.ctags[path].updateTask != nil:
            self.ctags[path].updateTask.reschedule()
        )

      self.ctags[path] = CTagsFile(path: path)
      self.ctags[path].updateTask = startDelayedPaused(500, repeat=false):
        asyncSpawn self.loadCTagsFile(path)

      self.loadCTags(path, f.ensureMove)
    except CatchableError as e:
      log lvlWarn, &"Failed to update ctag file '{path}': {e.msg}"

  proc updateCTagFiles(self: LanguageServerCTags) {.async.} =
    try:
      let paths = self.config.get("lsp.ctags.paths", newSeq[string]())
      for path in paths:
        if path in self.ctags:
          continue
        asyncSpawn self.updateCTagFile(path)
    except CatchableError as e:
      log lvlWarn, &"Failed to update ctag files: {e.msg}"

  var gLanguageServerCtags: LanguageServerCTags = nil
  proc getLanguageServerCTags*(): LanguageServerCTags =
    {.gcsafe.}:
      return gLanguageServerCtags

  proc init_module_language_server_ctags*() {.cdecl, exportc, dynlib.} =
    let services = getServices()
    if services == nil:
      log lvlWarn, &"Failed to initialize init_module_language_server_ctags: no services found"
      return

    var ls: LanguageServerCTags = newLanguageServerCTags(services)
    gLanguageServerCtags = ls

    let events = services.getService(EventService)
    let documents = services.getServiceChecked(DocumentEditorService)

    proc handleDocumentSaved(event, payload: string) {.gcsafe, raises: [].} =
      try:
        let id = payload.parseBiggestUInt.DocumentId
        if documents.getDocument(id).getSome(doc):
          let language = doc.getLanguageComponent().getOr:
            return
          if doc.getLanguageServerComponent().getSome(comp):
            if comp.hasLanguageServer(ls):
              asyncSpawn ls.loadCTagsCommand(language.languageId, doc.filename)
      except CatchableError as e:
        log lvlWarn, &"Error: {e.msg}"
    events.get.listen(newId(), "document/*/saved", handleDocumentSaved)

    proc handleEditorRegistered(event, payload: string) {.gcsafe, raises: [].} =
      try:
        let id = payload.parseBiggestUInt.EditorIdNew
        if documents.getEditor(id).getSome(editor):
          let doc = editor.getEditorDocument()
          let config = doc.getConfigComponent().getOr:
            return
          let lsps = doc.getLanguageServerComponent().getOr:
            return
          let language = doc.getLanguageComponent().getOr:
            return

          let languages = config.get("lsp.ctags.languages", newSeq[string]())
          if language.languageId in languages or "*" in languages:
            discard lsps.addLanguageServer(ls)
      except CatchableError as e:
        log lvlWarn, &"Error: {e.msg}"
    events.get.listen(newId(), "editor/*/registered", handleEditorRegistered)

    discard ls.config.onConfigChanged.subscribe proc(key: string) =
      if key == "" or key == "lsp" or key == "lsp.ctags" or key == "lsp.ctags.paths":
        asyncSpawn ls.updateCTagFiles()

    let eventService = getServiceChecked(EventService)
    eventService.listen(newId(), "workspace/added"):
      proc(event, payload: string) =
        asyncSpawn ls.updateCTagFiles()
