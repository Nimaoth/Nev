#use workspace_edit log layout text_editor_component treesitter_component command_service event_service language_server_component selector_popup input_handler
import std/[strformat, strutils, os, sets, tables, options, json, sequtils, uri]
import misc/[id, custom_logger, util, custom_async, async_process, event, response, rope_utils, array_view, jsonex, myjsonutils]
import language_server
import language_server

# import std/[typedthreads]
# import misc/[custom_unicode, id, jsonex]

const currentSourcePath2 = currentSourcePath()
include module_base

type
  LspServerStatus* = enum
    lssNotStarted
    lssStarting
    lssRunning
    lssFailed
    lssDisabled

  LspServerInfo* = object
    name*: string
    status*: LspServerStatus
    command*: string
    languages*: seq[string]
    errors*: seq[string]
    logOptions*: seq[string] ## Non-default logging options.
    logStderr*: bool
    logMessages*: bool
    debugLog*: bool
    trace*: string
    logPath*: string

proc getOrCreateLanguageServerLSP*(name: string): Future[Option[LanguageServer]] {.rtl, gcsafe, async: (raises: []).}
proc lspGetServerInfos*(): seq[LspServerInfo] {.rtl, gcsafe, raises: [].}
proc lspIsVerboseLogging*(): bool {.rtl, gcsafe, raises: [].}
proc lspSetVerboseLogging*(val: bool) {.rtl, gcsafe, raises: [].}
proc lspSetServerLogOption*(name: string, option: string, val: bool) {.rtl, gcsafe, raises: [].}
proc lspSetServerTrace*(name: string, trace: string) {.rtl, gcsafe, raises: [].}
proc lspRestartServer*(name: string) {.rtl, gcsafe, raises: [].}

when implModule:
  import language_server_component, text_component, treesitter_component, language_component
  import workspace_edit
  import workspace as ws
  import lsp_client
  import scripting_api except DocumentEditor, TextDocumentEditor, AstDocumentEditor
  import treesitter/[treesitter_type_conv]
  import service, event_service, document_editor, document, config_provider, vfs, vfs_service, selector_popup/builder
  import nimsumtree/[arc, rope, buffer]
  import layout/layout, command_service, toast
  import finder, data_previewer
  import misc/delayed_task, misc/generational_seq

  logCategory "language-server-lsp"

  type
    LanguageServerLSP* = ref object of LanguageServer
      client: LSPClient
      initializedFuture: Future[bool]

      documentHandles: seq[tuple[document: Document, onEditHandle: Id]]

      thread: Thread[LSPClient]
      serverCapabilities*: ServerCapabilities
      fullDocumentSync: bool = false

      errors: seq[string]

      vfs: VFS
      localVfs: VFS
      editors: DocumentEditorService

    LanguageServerLspService* = ref object of DynamicService
      documents: DocumentEditorService
      workspace: Workspace
      config: ConfigService
      languageServers: Table[string, LanguageServerLSP]
      languageServersPerDocument*: Table[DocumentId, seq[LanguageServerLSP]]
      languageChangedHandles*: Table[DocumentId, Id]

  var lspLogSettingsTask: DelayedTask

  func serviceName*(_: typedesc[LanguageServerLspService]): string = "LanguageServerLspService"

  type LspLogSettings = object
    logStderr: bool
    logMessages: bool
    debugLog: bool
    trace: string

  proc readLogSettings(config: JsonNodeEx): LspLogSettings =
    ## Per server logging options, see the `lsp` setting.
    result = LspLogSettings(logStderr: true, logMessages: true, debugLog: false, trace: "off")
    if config == nil or config.kind != JObject:
      return
    result.logStderr = config.fields.getOrDefault("log-stderr", newJexBool(true)).jsonTo(bool).catch(true)
    result.logMessages = config.fields.getOrDefault("log-messages", newJexBool(true)).jsonTo(bool).catch(true)
    result.debugLog = config.fields.getOrDefault("debug-log", newJexBool(false)).jsonTo(bool).catch(false)
    let trace = config.fields.getOrDefault("trace", newJexNull()).jsonTo(string).catch("off")
    if trace in ["off", "messages", "verbose"]:
      result.trace = trace

  proc getOrCreateLanguageServerLSP*(self: LanguageServerLspService, name: string): Future[Option[LanguageServerLSP]] {.async.}

  proc updateLanguageServersForDocument(self: LanguageServerLspService, doc: Document) {.async.} =
    # log lvlWarn, &"updateLanguageServersForDocument {doc.filename}"
    let lsComp = doc.getLanguageServerComponent().getOr:
      return
    let language = doc.getLanguageComponent().getOr:
      return

    # Documents of the git vfs (staged files, revisions) have no file the language server could read.
    if doc.filename.startsWith("git://"):
      return

    if self.languageServersPerDocument.contains(doc.id):
      for ls in self.languageServersPerDocument[doc.id]:
        discard lsComp.removeLanguageServer(ls)
      self.languageServersPerDocument.del(doc.id)

    let languageId = language.languageId
    if languageId == "":
      return

    let lsps = self.config.runtime.get("lsp", newJexObject())
    if lsps == nil or lsps.kind != JObject:
      return

    var languageServers = newSeq[LanguageServerLSP]()
    for name, config in lsps.fields.pairs:
      try:
        if config.kind != JObject:
          if config.kind != JNull:
            log lvlError, &"Invalid LSP config (expected object): {config}"
          continue

        if config.hasKey("enabled"):
          let enabled = config["enabled"]
          if enabled.kind == JBool and enabled.getBool == false:
            continue

        if not config.hasKey("command"):
          continue

        type LspConfig = object
          languages: seq[string]

        let lspConfig = config.jsonTo(LspConfig, Joptions(allowExtraKeys: true, allowMissingKeys: false))
        if languageId in lspConfig.languages or "*" in lspConfig.languages:
          let ls = self.getOrCreateLanguageServerLSP(name).await
          if ls.isSome:
            languageServers.add(ls.get)
      except:
        discard

    if not doc.isInitialized or language.languageId != languageId:
      return

    var languageServersAdded = newSeq[LanguageServerLSP]()
    for ls in languageServers:
      if lsComp.addLanguageServer(ls):
        languageServersAdded.add(ls)

    if languageServersAdded.len > 0:
      self.languageServersPerDocument[doc.id] = languageServersAdded

  proc handleWorkspaceConfigurationRequest*(self: LanguageServerLSP, params: language_server.ConfigurationParams):
      Future[seq[JsonNode]] {.gcsafe, async.} =
    var res = newSeq[JsonNode]()

    # logScope lvlInfo, &"handleWorkspaceConfigurationRequest {params}"
    # todo: this function is quite slow (up to 100ms)

    {.gcsafe.}:
      let config = getServices().getServiceChecked(ConfigService)
      let workspaceConfigName = config.runtime.get("lsp." & self.name & ".workspace-configuration-name", "settings")

      for item in params.items:
        # todo: implement scopeUri support
        if item.section.isNone:
          let key = ["lsp", self.name, workspaceConfigName].filterIt(it.len > 0).join(".")
          res.add config.runtime.get(key, newJNull())
          continue

        let key = ["lsp", self.name, workspaceConfigName, item.section.get].filterIt(it.len > 0).join(".")
        res.add config.runtime.get(key, newJNull())

    return res

  proc handleApplyWorkspaceEditRequest*(self: LanguageServerLSP, params: language_server.ApplyWorkspaceEditParams):
      Future[language_server.ApplyWorkspaceEditResponse] {.gcsafe, async.} =
    discard

    # todo: nice error messages when failing
    if applyWorkspaceEdit(self.editors, self.vfs, params.edit).await:
      return language_server.ApplyWorkspaceEditResponse(
        applied: true,
      )
    else:
      return language_server.ApplyWorkspaceEditResponse(
        applied: false,
        failureReason: "Internal error".some,
      )

  proc handleWorkspaceConfigurationRequests(self: LanguageServerLSP) {.async.} =
    while self.client != nil:
      let params = self.client.workspaceConfigurationRequestChannel.recv().await.getOr:
        log lvlInfo, &"[{self.name}] handleWorkspaceConfigurationRequests: channel closed"
        return

      if self.client.isNil:
        break

      let response = await self.handleWorkspaceConfigurationRequest(params)
      await self.client.workspaceConfigurationResponseChannel.send(response)

    log lvlInfo, &"[{self.name}] handleWorkspaceConfigurationRequests: client gone"

  proc handleApplyWorkspaceEditRequests(self: LanguageServerLSP) {.async.} =
    while self.client != nil:
      let params = self.client.workspaceApplyEditRequestChannel.recv().await.getOr:
        log lvlInfo, &"[{self.name}] handleApplyWorkspaceEditRequests: channel closed"
        return

      if self.client.isNil:
        break

      let response = await self.handleApplyWorkspaceEditRequest(params)
      await self.client.workspaceApplyEditResponseChannel.send(response)

    log lvlInfo, &"[{self.name}] handleApplyWorkspaceEditRequests: client gone"

  proc handleMessages(self: LanguageServerLSP) {.async.} =
    let toast = getServiceChecked(ToastService)
    while self.client != nil:
      let (messageType, message) = self.client.messageChannel.recv().await.getOr:
        log lvlInfo, &"[{self.name}] handleMessages: channel closed"
        return

      if self.client.isNil:
        break

      log lvlInfo, &"[{self.name}] {messageType}: {message}"
      self.onMessage.invoke (messageType, message)

      let color = case messageType
      of MessageType.Error: "error"
      of MessageType.Warning: "warning"
      of MessageType.Info: "info"
      of MessageType.Log: "hint"
      of MessageType.Debug: "debug"

      toast.showToast(self.name, message, color)

    log lvlInfo, &"[{self.name}] handleMessages: client gone"

  proc handleDiagnostics(self: LanguageServerLSP) {.async.} =
    while self.client != nil:
      let diagnostics = self.client.diagnosticChannel.recv().await.getOr:
        log lvlInfo, &"[{self.name}] handleDiagnostics: channel closed"
        return

      if self.client.isNil:
        break

      # debugf"textDocument/publishDiagnostics: {diagnostics}"
      self.onDiagnostics.invoke diagnostics

    log lvlInfo, &"[{self.name}] handleDiagnostics: client gone"

  proc handleErrors(self: LanguageServerLSP) {.async.} =
    while self.client != nil:
      let error = self.client.errorChannel.recv().await.getOr:
        log lvlInfo, &"[{self.name}] handleDiagnostics: channel closed"
        return

      if self.client.isNil:
        break

      log lvlError, error
      self.errors.add error

    log lvlInfo, &"[{self.name}] handleDiagnostics: client gone"

  proc lspStop*(self: LanguageServer) {.gcsafe, raises: [].} =
    let self = self.LanguageServerLSP
    if self.client.isNil:
      return
    log lvlInfo, fmt"[{self.name}] Stopping language server for '{self.name}'"
    asyncSpawn self.client.stop()
    self.client = nil
    # Editors can still hold on to the stopped server, an empty capability set makes requests return early.
    self.serverCapabilities = ServerCapabilities()
    self.capabilities = ServerCapabilities()

  proc toVfsPath*(self: LanguageServerLSP, lspPath: string): string =
    let localPath = lspPath.decodeUrl.parseUri.path.normalizePathUnix
    return self.localVfs.normalize(localPath)

  proc lspGetCompletionTriggerChars*(self: LanguageServer): set[char] =
    let self = self.LanguageServerLSP
    if self.serverCapabilities.completionProvider.getSome(opts):
      for s in opts.triggerCharacters:
        if s.len == 0: continue
        result.incl s[0]

  template locationsResponseToDefinitions(parsedResponse: untyped): untyped =
    block:
      if parsedResponse.asLocation().getSome(loc):
        @[Definition(
          filename: self.toVfsPath(loc.uri),
          location: (line: loc.`range`.start.line, column: loc.`range`.start.character)
        )]

      elif parsedResponse.asLocationSeq().getSome(locations) and locations.len > 0:
        var res = newSeq[Definition]()
        for location in locations:
          res.add Definition(
            filename: self.toVfsPath(location.uri),
            location: (line: location.`range`.start.line, column: location.`range`.start.character)
          )
        res

      elif parsedResponse.asLocationLinkSeq().getSome(locations) and locations.len > 0:
        var res = newSeq[Definition]()
        for location in locations:
          res.add Definition(
            filename: self.toVfsPath(location.targetUri),
            location: (
              line: location.targetSelectionRange.start.line,
              column: location.targetSelectionRange.start.character
            )
          )
        res

      else:
        newSeq[Definition]()

  # todo: change return type to Response[seq[Definition]]
  proc lspGetDefinition*(self: LanguageServer, filename: string, location: Cursor): Future[seq[Definition]] {.async.} =
    let self = self.LanguageServerLSP
    if self.serverCapabilities.definitionProvider.isNone:
      return @[]

    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.getDefinition(localizedPath, location.line, location.column)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getDefinition('{filename}', {location}): {response.error}")
      return newSeq[Definition]()

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled get definition ({response.id}) for '{filename}':{location}")
      return newSeq[Definition]()

    let parsedResponse = response.result

    let res = parsedResponse.locationsResponseToDefinitions()
    return res

  # todo: change return type to Response[seq[Definition]]
  proc lspGetDeclaration*(self: LanguageServer, filename: string, location: Cursor):
      Future[seq[Definition]] {.async.} =
    let self = self.LanguageServerLSP

    if self.serverCapabilities.declarationProvider.isNone:
      return @[]

    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.getDeclaration(localizedPath, location.line, location.column)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getDeclaration('{filename}', {location}): {response.error}")
      return newSeq[Definition]()

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled get declaration ({response.id}) for '{filename}':{location}")
      return newSeq[Definition]()

    let parsedResponse = response.result

    let res = parsedResponse.locationsResponseToDefinitions()
    return res

  # todo: change return type to Response[seq[Definition]]
  proc lspGetTypeDefinition*(self: LanguageServer, filename: string, location: Cursor):
      Future[seq[Definition]] {.async.} =
    let self = self.LanguageServerLSP

    if self.serverCapabilities.typeDefinitionProvider.isNone:
      return @[]

    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.getTypeDefinitions(localizedPath, location.line, location.column)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getTypeDefinition('{filename}', {location}): {response.error}")
      return newSeq[Definition]()

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled get type definition ({response.id}) for '{filename}':{location}")
      return newSeq[Definition]()

    let parsedResponse = response.result

    let res = parsedResponse.locationsResponseToDefinitions()
    return res

  # todo: change return type to Response[seq[Definition]]
  proc lspGetImplementation*(self: LanguageServer, filename: string, location: Cursor):
      Future[seq[Definition]] {.async.} =
    let self = self.LanguageServerLSP

    if self.serverCapabilities.implementationProvider.isNone:
      return @[]

    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.getImplementation(localizedPath, location.line, location.column)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getImplementation('{filename}', {location}): {response.error}")
      return newSeq[Definition]()

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled get implementation ({response.id}) for '{filename}':{location}")
      return newSeq[Definition]()

    let parsedResponse = response.result

    let res = parsedResponse.locationsResponseToDefinitions()
    return res

  # todo: change return type to Response[seq[Definition]]
  proc lspGetReferences*(self: LanguageServer, filename: string, location: Cursor):
      Future[seq[Definition]] {.async.} =
    let self = self.LanguageServerLSP

    if self.serverCapabilities.referencesProvider.isNone:
      return @[]

    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.getReferences(localizedPath, location.line, location.column)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getReferences('{filename}', {location}): {response.error}")
      return newSeq[Definition]()

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled get references ({response.id}) for '{filename}':{location}")
      return newSeq[Definition]()

    let parsedResponse = response.result

    if parsedResponse.asLocationSeq().getSome(locations) and locations.len > 0:
      var res = newSeq[Definition]()
      for location in locations:
        res.add Definition(
          filename: self.toVfsPath(location.uri),
          location: (line: location.`range`.start.line, column: location.`range`.start.character)
        )
      return res

    return newSeq[Definition]()

  proc lspSwitchSourceHeader*(self: LanguageServer, filename: string): Future[Option[string]] {.async.} =
    let self = self.LanguageServerLSP
    if self.client.isNil:
      return string.none
    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.switchSourceHeader(localizedPath)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in switchSourceHeader('{filename}'): {response.error}")
      return string.none

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled switch source header ({response.id}) for '{filename}'")
      return string.none

    if response.result.len == 0:
      return string.none

    return response.result.decodeUrl.parseUri.path.normalizePathUnix.some

  # todo: change return type to Response
  proc lspGetHover*(self: LanguageServer, filename: string, location: Cursor):
      Future[Option[string]] {.async.} =
    let self = self.LanguageServerLSP

    if self.serverCapabilities.hoverProvider.isNone:
      return string.none

    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.getHover(localizedPath, location.line, location.column)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getHover('{filename}', {location}): {response.error}")
      return string.none

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled hover ({response.id}) for '{filename}':{location} ")
      return string.none

    let parsedResponse = response.result

    # important: the order of these checks is important
    if parsedResponse.contents.asMarkedStringVariantSeq().getSome(markedStrings):
      for markedString in markedStrings:
        if markedString.asString().getSome(str) and str.len > 0:
          return str.some
        if markedString.asMarkedStringObject().getSome(str) and str.value.len > 0:
          # todo: language
          return str.value.some

      return string.none

    if parsedResponse.contents.asMarkupContent().getSome(markupContent) and markupContent.value.len > 0:
      return markupContent.value.some

    if parsedResponse.contents.asMarkedStringVariant().getSome(markedString):
      debugf"marked string variant: {markedString}"

      if markedString.asString().getSome(str) and str.len > 0:
        debugf"string: {str}"
        return str.some

      if markedString.asMarkedStringObject().getSome(str) and str.value.len > 0:
        debugf"string object lang: {str.language}, value: {str.value}"
        return str.value.some

      return string.none

    return string.none

  proc lspGetSignatureHelp*(self: LanguageServer, filename: string, location: Cursor): Future[Response[seq[language_server.SignatureHelpResponse]]] {.async.} =
    let self = self.LanguageServerLSP

    if self.serverCapabilities.signatureHelpProvider.isNone:
      return success[seq[language_server.SignatureHelpResponse]](@[])

    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.getSignatureHelp(localizedPath, location.line, location.column)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getSignatureHelp('{filename}', {location}): {response.error}")
      return response.to(seq[language_server.SignatureHelpResponse])

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled inlay hints ({response.id}) for '{filename}':{selection} ")
      return response.to(seq[language_server.SignatureHelpResponse])

    let parsedResponse = response.result
    var res = newSeq[language_server.SignatureHelpResponse](1)
    res[0] = parsedResponse
    return success[seq[language_server.SignatureHelpResponse]](res)

  proc lspGetInlayHints*(self: LanguageServer, filename: string, selection: Selection):
      Future[Response[seq[language_server.InlayHint]]] {.async.} =
    let self = self.LanguageServerLSP

    if self.serverCapabilities.inlayHintProvider.isNone:
      return success[seq[language_server.InlayHint]](@[])

    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.getInlayHints(localizedPath, selection)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getInlayHints('{filename}', {selection}): {response.error}")
      return response.to(seq[language_server.InlayHint])

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled inlay hints ({response.id}) for '{filename}':{selection} ")
      return response.to(seq[language_server.InlayHint])

    let parsedResponse = response.result

    if parsedResponse.getSome(inlayHints):
      var hints: seq[language_server.InlayHint]
      for hint in inlayHints:
        let label = case hint.label.kind:
          of JString: hint.label.getStr
          of JArray:
            if hint.label.elems.len == 0:
              ""
            else:
              hint.label.elems[0]["value"].getStr
          else:
            ""

        hints.add language_server.InlayHint(
          location: (hint.position.line, hint.position.character),
          label: label,
          kind: hint.kind.mapIt(case it
            of language_server.InlayHintKind.Type: language_server.InlayHintKind.Type
            of language_server.InlayHintKind.Parameter: language_server.InlayHintKind.Parameter
          ),
          textEdits: hint.textEdits.mapIt(
            language_server.TextEdit(selection: it.`range`.toSelection, newText: it.newText)),
          # tooltip*: Option[string] # | MarkupContent # todo
          paddingLeft: hint.paddingLeft.get(false),
          paddingRight: hint.paddingRight.get(false),
          data: hint.data
        )

      return success[seq[language_server.InlayHint]](hints)

    # todo: better error message
    return errorResponse[seq[language_server.InlayHint]](-1, "Invalid response")

  proc toInternalSymbolKind(symbolKind: SymbolKind): SymbolType =
    try:
      return SymbolType(symbolKind.ord)
    except:
      return SymbolType.Unknown

  # todo: change return type to Response
  proc lspGetSymbols*(self: LanguageServer, filename: string): Future[seq[Symbol]] {.async.} =
    let self = self.LanguageServerLSP
    var completions: seq[Symbol]

    if self.serverCapabilities.documentSymbolProvider.isNone:
      return completions

    debugf"[getSymbols] {filename}"
    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.getSymbols(localizedPath)

    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getSymbols('{filename}'): {response.error}")
      return completions

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled symbols ({response.id}) for '{filename}' ")
      return completions

    let parsedResponse = response.result

    if parsedResponse.asDocumentSymbolSeq().getSome(symbols):
      for r in symbols:
        completions.add Symbol(
          location: (line: r.range.start.line, column: r.range.start.character),
          name: r.name,
          symbolType: r.kind.toInternalSymbolKind,
          filename: filename,
        )

        for child in r.children:
          completions.add Symbol(
            location: (line: child.range.start.line, column: child.range.start.character),
            name: child.name,
            symbolType: child.kind.toInternalSymbolKind,
            filename: filename,
          )


    elif parsedResponse.asSymbolInformationSeq().getSome(symbols):
      for r in symbols:
        let symbolKind = r.kind.toInternalSymbolKind

        completions.add Symbol(
          location: (line: r.location.range.start.line, column: r.location.range.start.character),
          name: r.name,
          symbolType: symbolKind,
          filename: self.toVfsPath(r.location.uri),
        )

    return completions

  # todo: change return type to Response
  proc lspGetWorkspaceSymbols*(self: LanguageServer, filename: string, query: string): Future[seq[Symbol]] {.async.} =
    let self = self.LanguageServerLSP
    var completions: seq[Symbol]

    if self.serverCapabilities.workspaceSymbolProvider.isNone:
      return completions

    let response = await self.client.getWorkspaceSymbols(query)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getWorkspaceSymbols('{query}'): {response.error}")
      return completions

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled workspace symbols ({response.id}) for '{query}' ")
      return completions

    let parsedResponse = response.result

    if parsedResponse.asWorkspaceSymbolSeq().getSome(symbols):
      for r in symbols:
        let (path, location) = if r.location.asLocation().getSome(location) and r.location.node.hasKey("range"):
          let cursor = (line: location.range.start.line, column: location.range.start.character)
          (self.toVfsPath(location.uri), cursor.some)
        elif r.location.asUriObject().getSome(uri):
          (self.toVfsPath(uri.uri), Cursor.none)
        else:
          log lvlWarn, fmt"[{self.name}] Failed to parse workspace symbol location: {r.location}"
          continue

        let symbolKind = r.kind.toInternalSymbolKind

        completions.add Symbol(
          location: location.get((0, 0)),
          name: r.name,
          symbolType: symbolKind,
          filename: path,
        )

    elif parsedResponse.asSymbolInformationSeq().getSome(symbols):
      for r in symbols:
        let symbolKind = r.kind.toInternalSymbolKind

        completions.add Symbol(
          location: (line: r.location.range.start.line, column: r.location.range.start.character),
          name: r.name,
          symbolType: symbolKind,
          filename: self.toVfsPath(r.location.uri),
        )

    else:
      log lvlWarn, &"[{self.name}] Failed to parse getWorkspaceSymbols response"

    return completions

  proc lspResolveWorkspaceSymbol*(self: LanguageServer, symbol: language_server.WorkspaceSymbol): Future[Option[Definition]] {.async.} =
    let self = self.LanguageServerLSP

    let resolveProvider = self.serverCapabilities.workspaceSymbolProvider
      .asWorkspaceSymbolOptions
      .map(proc(o: WorkspaceSymbolOptions): bool = o.resolveProvider)
      .get(false)

    if not resolveProvider:
      return Definition.none

    let response = await self.client.resolveWorkspaceSymbol(symbol)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in resolveWorkspaceSymbol: {response.error}")
      return Definition.none

    if response.isCanceled:
      return Definition.none

    let resolved = response.result
    if resolved.location.asLocation().getSome(loc):
      return Definition(
        filename: self.toVfsPath(loc.uri),
        location: (loc.range.start.line, loc.range.start.character),
      ).some
    return Definition.none

  proc lspGetWorkspaceSymbolsRaw*(self: LanguageServer, filename: string, query: string): Future[seq[WorkspaceSymbolRaw]] {.async.} =
    let self = self.LanguageServerLSP
    var res: seq[WorkspaceSymbolRaw]

    if self.serverCapabilities.workspaceSymbolProvider.isNone:
      return res

    let response = await self.client.getWorkspaceSymbols(query)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getWorkspaceSymbolsRaw('{query}'): {response.error}")
      return res

    if response.isCanceled:
      return res

    let parsedResponse = response.result
    if parsedResponse.asWorkspaceSymbolSeq().getSome(symbols):
      for r in symbols:
        let (path, location) = if r.location.asLocation().getSome(loc) and r.location.node.hasKey("range"):
          (self.toVfsPath(loc.uri), (loc.range.start.line, loc.range.start.character).Cursor.some)
        elif r.location.asUriObject().getSome(uri):
          (self.toVfsPath(uri.uri), Cursor.none)
        else:
          log lvlWarn, fmt"[{self.name}] Failed to parse workspace symbol location: {r.location}"
          continue
        res.add WorkspaceSymbolRaw(symbol: r, path: path, location: location)

    elif parsedResponse.asSymbolInformationSeq().getSome(symbols):
      for r in symbols:
        let loc = (r.location.range.start.line, r.location.range.start.character)
        res.add WorkspaceSymbolRaw(
          symbol: WorkspaceSymbol(
            name: r.name,
            kind: r.kind,
            tags: r.tags,
            containerName: r.containerName,
            location: WorkspaceLocationVariant.init(r.location),
          ),
          path: self.toVfsPath(r.location.uri),
          location: loc.Cursor.some,
        )

    else:
      log lvlWarn, &"[{self.name}] Failed to parse getWorkspaceSymbolsRaw response"

    return res

  proc lspGetDiagnostics*(self: LanguageServer, filename: string):
      Future[Response[seq[language_server.LspDiagnostic]]] {.async.} =
    let self = self.LanguageServerLSP
    # debugf"getDiagnostics: {filename}"

    if self.serverCapabilities.diagnosticProvider.isNone:
      return success[seq[language_server.LspDiagnostic]](@[])

    let localizedPath = self.vfs.localize(filename)
    let response = await self.client.getDiagnostics(localizedPath)
    if response.isError:
      log(lvlWarn, &"[{self.name}] Error in getDiagnostics('{filename}'): {response.error}")
      return response.to(seq[language_server.LspDiagnostic])

    if response.isCanceled:
      # log(lvlInfo, &"[{self.name}] Canceled diagnostics ({response.id}) for '{filename}' ")
      return response.to(seq[language_server.LspDiagnostic])

    let report = response.result

    if report.asRelatedFullDocumentDiagnosticReport().getSome(report):
      return success[seq[language_server.LspDiagnostic]](report.items)

    # todo: better error message
    return errorResponse[seq[language_server.LspDiagnostic]](-1, "Invalid response")

  proc lspGetCompletions*(self: LanguageServer, filename: string, location: Cursor):
      Future[Response[CompletionList]] {.async.} =
    let self = self.LanguageServerLSP
    if self.serverCapabilities.completionProvider.isNone:
      return success(CompletionList())
    let localizedPath = self.vfs.localize(filename)
    return await self.client.getCompletions(localizedPath, location.line, location.column)

  proc lspGetCodeActions*(self: LanguageServer, filename: string, selection: Selection, diagnostics: seq[language_server.LspDiagnostic]):
      Future[Response[language_server.CodeActionResponse]] {.async.} =
    let self = self.LanguageServerLSP
    if self.serverCapabilities.codeActionProvider.isNone:
      return success(language_server.CodeActionResponse.default)
    let localizedPath = self.vfs.localize(filename)
    return await self.client.getCodeActions(localizedPath, selection, diagnostics)

  proc lspRename*(self: LanguageServer, filename: string, position: Cursor, newName: string): Future[Response[seq[language_server.WorkspaceEdit]]] {.async.} =
    let self = self.LanguageServerLSP
    if self.client.isNil:
      return errorResponse[seq[language_server.WorkspaceEdit]](0, "Language server stopped")
    let localizedPath = self.vfs.localize(filename)
    let res = await self.client.rename(localizedPath, position, newName)
    if res.isSuccess and res.result.getSome(edit):
      return success(@[edit])
    return res.to(seq[language_server.WorkspaceEdit])

  proc lspExecuteCommand*(self: LanguageServer, command: string, arguments: seq[JsonNode]): Future[Response[JsonNode]] {.async.} =
    let self = self.LanguageServerLSP
    if self.client.isNil:
      return errorResponse[JsonNode](0, "Language server stopped")
    return await self.client.executeCommand(command, arguments)

  proc lspConnect*(self: LanguageServer, document: Document) =
    let self = self.LanguageServerLSP
    log lvlInfo, fmt"[{self.name}] Connecting document (loadingAsync: {document.isLoadingAsync}, requiresLoad: {document.requiresLoad}) '{document.filename}'"
    let text = document.getTextComponent().getOr:
      return
    let language = document.getLanguageComponent().getOr:
      return

    if document.requiresLoad or document.isLoadingAsync:
      var handle = new Id
      handle[] = document.onDocumentLoaded.subscribe proc(document: Document): void =
        document.onDocumentLoaded.unsubscribe handle[]
        asyncSpawn self.client.notifyOpenedTextDocumentMain(language.languageId, document.localizedPath, $text.content)
    else:
      asyncSpawn self.client.notifyOpenedTextDocumentMain(language.languageId, document.localizedPath, $text.content)

    let onEditHandle = text.onEdit.subscribe proc(args: tuple[oldText: Rope, patch: Patch[Point]]): void {.gcsafe, raises: [].} =
      # debugf"TEXT INSERTED {args.document.localizedPath}:{args.location}: {args.text}"
      # todo: we should batch these, as onEdit can be called multiple times per frame
      # especially for full document sync
      let version = text.buffer.history.versions.high
      let localizedPath = document.localizedPath
      if self.client.isNil:
        return

      if self.fullDocumentSync:
        asyncSpawn self.client.notifyTextDocumentChangedMain(localizedPath, version, $text.content)
      else:
        var c = text.content.cursorT(Point)
        # todo: currently relies on edits being sorted
        let changes = args.patch.edits.mapIt(block:
          c.seekForward(it.new.a)
          let text = c.slice(it.new.b)
          var oldAdjusted: rope.Range[Point]
          oldAdjusted.a = it.new.a
          oldAdjusted.b = oldAdjusted.a + (it.old.b - it.old.a).toPoint
          TextDocumentContentChangeEvent(range: language_server.toLspRange(oldAdjusted.toSelection), text: $text)
        )
        asyncSpawn self.client.notifyTextDocumentChangedMain(localizedPath, version, changes)

    self.documentHandles.add (document.Document, onEditHandle)

  proc lspDisconnect*(self: LanguageServer, document: Document) {.gcsafe, raises: [].} =
    let self = self.LanguageServerLSP
    log lvlInfo, fmt"[{self.name}] Disconnecting document '{document.filename}'"
    let text = document.getTextComponent().getOr:
      return

    for i, d in self.documentHandles:
      if d.document != document:
        continue

      text.onEdit.unsubscribe d.onEditHandle
      self.documentHandles.removeSwap i
      break

    if self.client.isNil:
      return

    asyncSpawn self.client.notifyClosedTextDocumentMain(document.localizedPath)

    if self.documentHandles.len == 0:
      self.stop()

      if ({.gcsafe.}: getServices()) == nil:
        # during shutdown
        return
      let service = ({.gcsafe.}: getServices().getService(LanguageServerLspService).get)
      for (language, ls) in service.languageServers.pairs:
        if ls == self:
          log lvlInfo, &"[{self.name}] Removed language server for '{language}' from global language server list"
          service.languageServers.del language
          break

  proc getOrCreateLanguageServerLSP*(self: LanguageServerLspService, name: string): Future[Option[LanguageServerLSP]] {.gcsafe, async.} =

    try:
      if self.languageServers.contains(name):
        try:
          let ls = self.languageServers[name]

          let initialized = await ls.initializedFuture
          if not initialized:
            return LanguageServerLSP.none

          return ls.some
        except:
          log lvlWarn, &"Failed to get language server '{name}': {getCurrentExceptionMsg()}"
          return LanguageServerLSP.none

      let config = self.config.runtime.get("lsp." & name, newJexNull())
      if config.isNil or config.kind != JObject:
        return LanguageServerLSP.none

      log lvlInfo, fmt"Starting language server for {name} with config {config}"

      if not config.hasKey("command"):
        log lvlError, &"Missing command in config for language server '{name}'"
        return LanguageServerLSP.none

      let command = config["command"].jsonTo(seq[string])
      if command.len == 0:
        log lvlError, &"Empty command in config for language server '{name}'"
        return LanguageServerLSP.none

      let initializationOptionsName = config.fields.getOrDefault("initialization-options-name", newJexNull()).jsonTo(string).catch("settings")
      let userOptions = config.fields.getOrDefault(initializationOptionsName, newJexNull()).toJson

      let workspaceInfo = self.workspace.info.some
      let killOnExit = config.fields.getOrDefault("kill-on-exit", newJexBool(true)).jsonTo(bool).catch(true)

      let exePath = command[0]
      var args = newSeq[string]()
      if command.len > 1:
        args = command[1..^1]

      let workspaces = @[self.workspace.getWorkspacePath()]
      let logSettings = readLogSettings(config)
      var client = newLSPClient(workspaceInfo, userOptions, exePath, workspaces, args, killOnExit, name,
        logSettings.logStderr, logSettings.logMessages, logSettings.debugLog, logSettings.trace)
      client.name = name

      var lsp = LanguageServerLSP(client: client, name: name)
      lsp.stopImpl = lspStop
      lsp.getCompletionTriggerCharsImpl = lspGetCompletionTriggerChars
      lsp.getDefinitionImpl = lspGetDefinition
      lsp.getDeclarationImpl = lspGetDeclaration
      lsp.getTypeDefinitionImpl = lspGetTypeDefinition
      lsp.getImplementationImpl = lspGetImplementation
      lsp.getReferencesImpl = lspGetReferences
      lsp.switchSourceHeaderImpl = lspSwitchSourceHeader
      lsp.getHoverImpl = lspGetHover
      lsp.getSignatureHelpImpl = lspGetSignatureHelp
      lsp.getInlayHintsImpl = lspGetInlayHints
      lsp.getSymbolsImpl = lspGetSymbols
      lsp.getWorkspaceSymbolsImpl = lspGetWorkspaceSymbols
      lsp.getWorkspaceSymbolsRawImpl = lspGetWorkspaceSymbolsRaw
      lsp.resolveWorkspaceSymbolImpl = lspResolveWorkspaceSymbol
      lsp.getDiagnosticsImpl = lspGetDiagnostics
      lsp.getCompletionsImpl = lspGetCompletions
      lsp.getCodeActionsImpl = lspGetCodeActions
      lsp.renameImpl = lspRename
      lsp.executeCommandImpl = lspExecuteCommand
      lsp.connectImpl = lspConnect
      lsp.disconnectImpl = lspDisconnect

      lsp.initializedFuture = newFuture[bool]("lsp.initializedFuture")
      self.languageServers[name] = lsp
      lsp.vfs = self.services.getServiceChecked(VFSService).vfs
      lsp.localVfs = lsp.vfs.getVFS("local://").vfs # todo
      lsp.editors = self.services.getServiceChecked(DocumentEditorService)
      lsp.refetchWorkspaceSymbolsOnQueryChange = true

      asyncSpawn lsp.handleWorkspaceConfigurationRequests()
      asyncSpawn lsp.handleApplyWorkspaceEditRequests()
      asyncSpawn lsp.handleMessages()
      asyncSpawn lsp.handleDiagnostics()
      asyncSpawn lsp.handleErrors()
      asyncSpawn client.handleResponses()

      lsp.thread.createThread(lspClientRunner, client)

      log lvlInfo, fmt"Started language server '{name}'"
      let serverCapabilities = client.initializedChannel.recv().await.get(ServerCapabilities.none)
      if serverCapabilities.getSome(capabilities):
        lsp.serverCapabilities = capabilities
        lsp.capabilities = capabilities
        lsp.initializedFuture.complete(true)

        let initialConfig = config.fields.getOrDefault("initial-configuration", newJexNull()).toJson
        if initialConfig.kind != JNull:
          asyncSpawn client.notifyConfigurationChangedChannel.send(initialConfig)

        if capabilities.textDocumentSync.asTextDocumentSyncKind().getSome(syncKind):
          if syncKind == TextDocumentSyncKind.Full:
            lsp.fullDocumentSync = true

        elif capabilities.textDocumentSync.asTextDocumentSyncOptions().getSome(syncOptions):
          if syncOptions.change == TextDocumentSyncKind.Full:
            lsp.fullDocumentSync = true

        return self.languageServers[name].some

      else:
        lsp.initializedFuture.complete(false)
        lsp.stop()
        return LanguageServerLSP.none
    except:
      log lvlError, &"Failed to create language server '{name}': {getCurrentExceptionMsg()}"
      return LanguageServerLSP.none

  proc getOrCreateLanguageServerLSP*(name: string): Future[Option[LanguageServer]] {.gcsafe, async: (raises: []).} =
    try:
      let service = getServices().getService(LanguageServerLspService).getOr:
        return LanguageServer.none
      let res = service.getOrCreateLanguageServerLSP(name).await
      if res.isNone:
        return LanguageServer.none
      return res.get.LanguageServer.some
    except CatchableError:
      return LanguageServer.none

  proc listLanguageServers(self: LanguageServerLspService) =
    var builder = SelectorPopupBuilder()
    builder.scope = "lsps".some
    builder.previewScale = 0.7
    builder.scaleX = 0.5
    builder.scaleY = 0.5

    var res = newSeq[FinderItem]()
    for (name, lsp) in self.languageServers.pairs:
      let status = if lsp.initializedFuture.finished:
        if lsp.initializedFuture.read:
          "Ok"
        else:
          "Failed"
      else:
        "Initializing..."
      res.add FinderItem(
        displayName: name,
        details: @[status],
        data: &"""Status: {status}
Errors:
  {lsp.errors.mapIt("\n" & it.indent(2)).join("")}
Server Capabilities: {lsp.serverCapabilities.toJson.pretty}"""
      )

    builder.previewer = newDataPreviewer(language="json".some).some

    let finder = newFinder(newStaticDataSource(res), filterAndSort=true)
    builder.finder = finder.some

    builder.handleItemConfirmed = proc(popup: ISelectorPopup, item: FinderItem): bool =
      true

    discard getServiceChecked(LayoutService).pushSelectorPopup(builder)

  proc applyLogSettings(self: LanguageServerLspService, lsp: LanguageServerLSP) =
    ## Applies changed logging options to a running client.
    if lsp.client.isNil:
      return
    let settings = readLogSettings(self.config.runtime.get("lsp." & lsp.name, newJexNull()))
    lsp.client.lspClientSetLogStderr(settings.logStderr)
    lsp.client.lspClientSetLogMessages(settings.logMessages)
    lsp.client.lspClientSetDebugLog(settings.debugLog)
    if settings.trace != lsp.client.lspClientGetTrace():
      asyncSpawn lsp.client.lspClientSetTrace(settings.trace)

  proc restartLanguageServerLSP(self: LanguageServerLspService, name: string) {.async.} =
    ## Stops the server and starts it again for all documents it was attached to. The new client reads
    ## the current settings, including the logging options changed at runtime.
    let config = self.config.runtime.get("lsp." & name, newJexNull())
    if config.isNil or config.kind != JObject:
      return
    let languages = config.fields.getOrDefault("languages", newJexNull()).jsonTo(seq[string]).catch(@[])
    var enabled = true
    if config.hasKey("enabled") and config["enabled"].kind == JBool:
      enabled = config["enabled"].getBool

    log lvlInfo, &"[{name}] Restarting language server"

    # Documents which had the server attached, plus open documents which it failed to attach to before.
    var docs: seq[Document]
    for doc in self.documents.documents:
      if doc.filename.startsWith("git://") or doc.getLanguageServerComponent().isNone:
        continue
      let attached = self.languageServersPerDocument.getOrDefault(doc.id).anyIt(it.name == name)
      var matches = false
      if enabled and doc.isInitialized:
        if doc.getLanguageComponent().getSome(language):
          matches = language.languageId in languages or "*" in languages
      if attached or matches:
        docs.add doc

    for doc in docs:
      if not self.languageServersPerDocument.contains(doc.id):
        continue
      let lsComp = doc.getLanguageServerComponent().get
      var remaining = newSeq[LanguageServerLSP]()
      for ls in self.languageServersPerDocument[doc.id]:
        if ls.name == name:
          # Detaching alone doesn't disconnect the document, the last disconnect stops the server.
          discard lsComp.removeLanguageServer(ls)
          ls.LanguageServer.disconnect(doc)
        else:
          remaining.add ls
      if remaining.len > 0:
        self.languageServersPerDocument[doc.id] = remaining
      else:
        self.languageServersPerDocument.del(doc.id)

    # A server without documents (still starting or failed) is not stopped by detaching.
    if self.languageServers.contains(name):
      let ls = self.languageServers[name]
      if not ls.client.isNil:
        ls.stop()
      self.languageServers.del(name)

    if not enabled:
      return

    for doc in docs:
      let lsComp = doc.getLanguageServerComponent().getOr:
        continue
      let ls = await self.getOrCreateLanguageServerLSP(name)
      if ls.isNone or not doc.isInitialized:
        continue
      if lsComp.addLanguageServer(ls.get):
        self.languageServersPerDocument.mgetOrPut(doc.id, @[]).add ls.get

  proc lspRestartServer*(name: string) {.gcsafe, raises: [].} =
    let service = getServices().getService(LanguageServerLspService).getOr:
      return
    asyncSpawn service.restartLanguageServerLSP(name)

  proc lspGetServerInfos*(): seq[LspServerInfo] {.gcsafe, raises: [].} =
    try:
      let service = getServices().getService(LanguageServerLspService).getOr:
        return
      let lsps = service.config.runtime.get("lsp", newJexObject())
      if lsps == nil or lsps.kind != JObject:
        return

      for name, config in lsps.fields.pairs:
        if config.kind != JObject or not config.hasKey("command"):
          continue

        var info = LspServerInfo(name: name, status: lssNotStarted, logPath: &"app://logs/lsp-client-{name}.log")
        info.command = config["command"].jsonTo(seq[string]).catch(@[]).join(" ")
        info.languages = config.fields.getOrDefault("languages", newJexNull()).jsonTo(seq[string]).catch(@[])
        let logSettings = readLogSettings(config)
        info.logStderr = logSettings.logStderr
        info.logMessages = logSettings.logMessages
        info.debugLog = logSettings.debugLog
        info.trace = logSettings.trace
        if logSettings.debugLog:
          info.logOptions.add "debug-log"
        if logSettings.trace != "off":
          info.logOptions.add "trace=" & logSettings.trace
        if not logSettings.logStderr:
          info.logOptions.add "no stderr"
        if not logSettings.logMessages:
          info.logOptions.add "no messages"

        if config.hasKey("enabled") and config["enabled"].kind == JBool and not config["enabled"].getBool:
          info.status = lssDisabled
        elif service.languageServers.contains(name):
          let lsp = service.languageServers[name]
          info.errors = lsp.errors
          info.status = if not lsp.initializedFuture.finished:
            lssStarting
          elif lsp.initializedFuture.read:
            lssRunning
          else:
            lssFailed
        result.add info
    except CatchableError:
      discard

  proc lspIsVerboseLogging*(): bool {.gcsafe, raises: [].} =
    lspIsLogVerbose()

  proc lspSetVerboseLogging*(val: bool) {.gcsafe, raises: [].} =
    lspLogVerbose(val)

  proc setServerLogSetting(name: string, option: string, value: JsonNodeEx) {.gcsafe, raises: [].} =
    ## Changes a logging option of a language server for this session and applies it to the running client.
    try:
      let service = getServices().getService(LanguageServerLspService).getOr:
        return
      service.config.runtime.set("lsp." & name & "." & option, value)
      service.config.onConfigChanged.invoke()
      if service.languageServers.contains(name):
        service.applyLogSettings(service.languageServers[name])
    except CatchableError as e:
      log lvlError, &"Failed to change '{option}' of language server '{name}': {e.msg}"

  proc lspSetServerLogOption*(name: string, option: string, val: bool) {.gcsafe, raises: [].} =
    if option in ["log-stderr", "log-messages", "debug-log"]:
      setServerLogSetting(name, option, newJexBool(val))

  proc lspSetServerTrace*(name: string, trace: string) {.gcsafe, raises: [].} =
    if trace in ["off", "messages", "verbose"]:
      setServerLogSetting(name, "trace", newJexString(trace))

  include generated/language_server_lsp_commands

  proc init_module_language_server_lsp*() {.cdecl, exportc, dynlib.} =
    log lvlWarn, &"init_module_language_server_lsp"
    let services = getServices()
    if services == nil:
      log lvlWarn, &"Failed to initialize init_module_language_server_lsp: no services found"
      return

    let lspService = LanguageServerLspService()
    lspService.documents = services.getServiceChecked(DocumentEditorService)
    lspService.workspace = services.getServiceChecked(Workspace)
    lspService.config = services.getServiceChecked(ConfigService)
    lspService.config.registerSetting(SettingDescription(key: "lsp", name: "lsp", kind: SettingKind.Other,
      typeName: "object", default: "{}",
      docs: "Language servers by name. Each has a command, the languages it handles and optional settings. " &
        "Logging options per server, all written to the server's log file: log-stderr (default true), " &
        "log-messages (window/logMessage and window/showMessage, default true), " &
        "trace (off, messages or verbose, default off) and debug-log (raw requests, responses and notifications, default false)."))

    services.addService(lspService)

    # Logging options can change at runtime, apply them to running servers.
    lspLogSettingsTask = newDelayedTask(1000, true, false,
      proc() {.gcsafe, raises: [].} =
        {.cast(gcsafe).}:
          for lsp in lspService.languageServers.values:
            lspService.applyLogSettings(lsp)
    )
    lspLogSettingsTask.schedule()

    let events = services.getService(EventService)
    let documents = services.getServiceChecked(DocumentEditorService)

    proc handleEditorRegistered(event, payload: string) {.gcsafe, raises: [].} =
      try:
        let id = payload.parseBiggestUInt.EditorIdNew
        if documents.getEditor(id).getSome(editor):
          let doc = editor.getEditorDocument()
          if doc.id in lspService.languageChangedHandles:
            return
          let language = doc.getLanguageComponent().getOr:
            return

          asyncSpawn lspService.updateLanguageServersForDocument(doc)

          proc handleLanguageChanged(l: LanguageComponent) {.raises: [].} =
            log lvlWarn, &"handleLanguageChanged {doc.filename}"
            asyncSpawn lspService.updateLanguageServersForDocument(doc)
          lspService.languageChangedHandles[doc.id] = language.onLanguageChanged.subscribe(handleLanguageChanged)
      except CatchableError as e:
        log lvlError, &"Error: {e.msg}"
    events.get.listen(newId(), "editor/*/registered", handleEditorRegistered)

    let commands = getServiceChecked(CommandService)
    registerCommands(commands)

  proc shutdown_module_language_server_lsp*() {.cdecl, exportc, dynlib.} =
    log lvlInfo, &"shutdown_module_language_server_lsp"
    let service = getServices().getServiceChecked(LanguageServerLspService)
    for languageServer in service.languageServers.values:
      if languageServer.client == nil:
        continue
      languageServer.stop()

    service.languageServers.clear()
