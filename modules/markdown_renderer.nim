#use treesitter treesitter_component vfs_service theme image_cache
import std/[options]
import service
import text/syntax_map
from nuigi import UiBuilder, UiNodeId

const currentSourcePath2 = currentSourcePath()
include module_base

# DLL API
{.push modrtl, gcsafe, raises: [].}
proc renderMarkdown*(b: var UiBuilder, text: string, basePath = "")
  ## Immediate mode markdown rendering. Call every frame inside the node that should contain the
  ## text (the content is laid out with fillX/fitY, so the parent needs a width).
  ## Parsing is cached per content and happens asynchronously; until the syntax tree is available
  ## the text is rendered as plain text.

proc renderMarkdownWithSyntaxMap*(b: var UiBuilder, text: string, syntaxMap: SyntaxMap, basePath = "")
  ## Like `renderMarkdown`, but uses a syntax map owned by the caller (e.g. of a text document)
  ## instead of parsing internally. `text` must be the content the map was created for; styles are
  ## only applied while the map's parsed content matches `text`, plain text is rendered otherwise.
  ## The renderer never sets the language or content of the map.

proc renderStreamingMarkdown*(b: var UiBuilder, text: string, owner: int32,
  messageId, blockId: string, basePath = "")
  ## Retains the last parsed revision while a streamed replacement is parsed.

proc clearMarkdownStreams*(owner: int32, messageId = "", blockId = "")
  ## Releases retained streaming revisions for a view, message, or block.

proc clearMarkdownCache*()

proc markdownOwnsFocus*(focusedNode: UiNodeId): bool
  ## Whether the node is the selectable root of a markdown block, which handles keyboard input
  ## (e.g. copying the selection) while focused.
{.pop.}

# Implementation
when implModule:
  import std/[tables, strutils, algorithm, sets, hashes]
  import nimsumtree/[rope]
  import misc/[util, custom_logger, custom_async, arena, array_view, event]
  import treesitter/[treesitter, treesitter_types]
  import nuigi/debug/profiler
  import text/syntax_map
  import vfs, vfs_service, platform
  import theme, chroma
  import image_cache
  import nuigi
  import nuigi/core/vecmath as nuiMath
  from nuigi/core/arena import allocArray
  from nuigi/core/array_view import `[]`, `[]=`
  import nuigi/widgets
  import nuigi/layout/flex
  import nuigi/layout/grid

  logCategory "markdown-renderer"

  const
    FlagBold = 1'u8
    FlagItalic = 2'u8
    FlagCode = 8'u8
    FlagHidden = 16'u8
    FlagLink = 32'u8
    FlagStrike = 64'u8
    StyleMask = FlagBold or FlagItalic or FlagCode or FlagLink or FlagStrike
    MaxCachedEntries = 64
    MaxStreamingEntries = 64
    MaxGeometries = 256
    MinCulledBlocks = 8 ## Fewer blocks than this are always built in full.
    CullOverscan = 300.0'f32 ## Minimum extra pixels built above and below the viewport.
    InlineQuerySource = """[
      (emphasis) (strong_emphasis) (code_span) (strikethrough)
      (inline_link) (full_reference_link) (collapsed_reference_link) (shortcut_link)
      (uri_autolink) (email_autolink) (image)
    ] @inline"""
    BlockQuerySource = """[
      (atx_h1_marker) (atx_h2_marker) (atx_h3_marker) (atx_h4_marker) (atx_h5_marker) (atx_h6_marker)
      (list_marker_minus) (list_marker_plus) (list_marker_star)
      (list_marker_dot) (list_marker_parenthesis)
      (task_list_marker_checked) (task_list_marker_unchecked)
      (pipe_table)
      (fenced_code_block) (indented_code_block)
      (link_reference_definition)
      (thematic_break) (block_quote) (block_quote_marker) (block_continuation)
    ] @marker"""
    HeadingScales = [2.0'f32, 1.6, 1.3, 1.15, 1.05, 1.0]
    ListIndentWidth = 8.0'f32 ## Pixels per leading space of a list marker.

  type
    BlockKind = enum
      Paragraph, Heading, ListItem, TableBlock, CodeBlock, RuleBlock, QuoteBlock

    CellRange = object
      first, last: int

    MarkdownCode = object
      endByte: int
      content: CellRange
      indent: int
      indented: bool

    MarkdownTable = object
      endByte: int
      alignments: seq[UiFlexJustify]
      rows: seq[seq[CellRange]]

    LineInfo = object
      kind: BlockKind
      level: int ## Heading level
      indent: int ## Columns before the list marker
      marker: string ## Original ordered-list marker, including its punctuation
      checkbox: uint8 ## 0 none, 1 unchecked, 2 checked

    ImageLink = object
      last: int
      path: string
      image: CachedImage

    InlineRun = object
      text: string
      flags: uint8

    SelUnitKind = enum
      SelInline, SelCode

    SelUnit = object
      ## A piece of text that can be selected: the lines of a paragraph, heading, list item or code block.
      kind: SelUnitKind
      text: string
      runs: seq[InlineRun]
      scale: float32
      lead: string ## List marker, only copied when the selection starts at the beginning of the unit.
      separator: string ## Text between this unit and the previous one when copying.

    SelPoint = object
      unit: int
      offset: int ## Byte offset into the unit's text.

    SelUnitHit = object
      ## A unit that was built in the last frame.
      unit: int
      nodeId: UiNodeId
      nodeIndex: int
      width: float32

    SelectMode = enum
      SelectChars, SelectWords, SelectBlocks

    SelectionState = ref object
      entryId: int
      revision: int
      anchor, head: SelPoint
      mode: SelectMode ## Granularity of dragging, chosen by the number of clicks.
      origin: tuple[first, last: SelPoint] ## Range selected by the initial double or triple click.
      selecting: bool ## The pointer is held down.
      shown: bool ## Set by the root each frame: the selection is non-empty and the root is focused.
      lastUsed: int
      last, current: seq[SelUnitHit]

    Entry = ref object
      text: string
      syntaxMap: SyntaxMap
      styles: seq[uint8] ## One flag byte per byte of `text`. Empty until the text has been parsed.
      lines: Table[int, LineInfo] ## Block info keyed by the byte offset of the line start.
      tables: Table[int, MarkdownTable]
      codeBlocks: Table[int, MarkdownCode]
      quoteDepths: Table[int, int]
      requestedLanguages: HashSet[string]
      images: Table[int, ImageLink]
      loadedImages: Table[string, CachedImage]
      updatingStyles: bool
      lastUsed: int
      blocks: seq[MdBlock] ## Cached result of `splitBlocks`, valid while `blocksValid`.
      blocksValid: bool
      revision: int ## Incremented whenever `blocks` is rebuilt.
      units: seq[SelUnit] ## Selectable text of `blocks`, in document order.

    StreamKey = tuple[owner: int32, message, content: string]

    StreamEntry = object
      displayed: Entry
      pending: Entry
      lastUsed: int

    Run = object
      text: string
      flags: uint8
      imagePath: string
      image: CachedImage

    Word = seq[Run]

    MdBlock = object
      info: LineInfo
      words: seq[Word]
      alignments: seq[UiFlexJustify]
      rows: seq[seq[seq[Word]]]
      code: MarkdownCode
      children: seq[MdBlock]
      unit: int = -1 ## Index into `Entry.units`, -1 if the block can't be selected.

    Geometry = ref object
      ## Block layout measured in a frame where every block was built.
      signature: int
      width, height: float32
      tops, heights: seq[float32]
      valid: bool
      lastFull: bool ## Whether the previous frame built all blocks.
      lastSignature: int
      lastWidth: float32
      lastUsed: int

    MarkdownRenderer = ref object
      services: Services
      vfs: VFS
      entries: Table[string, Entry]
      geometries: Table[uint64, Geometry] ## Keyed by the id of the markdown root node.
      externalEntries: Table[int, Entry] ## Keyed by the address of the caller's syntax map.
      streams: Table[StreamKey, StreamEntry]
      selections: Table[uint64, SelectionState] ## Keyed by the id of the node wrapping the markdown.
      tick: int
      languageLoading: bool
      languageReady: bool
      language: TSLanguage
      highlightQuery: TSQuery
      injectionQuery: TSQuery
      inlineQuery: Option[TSQuery]
      blockQuery: Option[TSQuery]

  var gRenderer: MarkdownRenderer

  proc loadInjectionLanguage(self: MarkdownRenderer, e: Entry, languageName: string) {.async.} =
    if languageName in e.requestedLanguages:
      return
    e.requestedLanguages.incl languageName
    let language = await getTreesitterLanguage(self.vfs, languageName)
    if language.isNone:
      log lvlWarn, &"Failed to load language '{languageName}'"
      return
    let lang = language.get
    discard await lang.queryFile(self.vfs, "highlights", &"app://languages/{languageName}/queries/highlights.scm", cacheOnFail = false)
    discard await lang.queryFile(self.vfs, "injections", &"app://languages/{languageName}/queries/injections.scm", cacheOnFail = false)
    e.syntaxMap.reparse()

  proc getInlineQuery(self: MarkdownRenderer, language: TSLanguage): Future[Option[TSQuery]] {.async.} =
    if self.inlineQuery.isNone:
      self.inlineQuery = await language.query("markdown_inline_styles", InlineQuerySource)
    return self.inlineQuery

  proc getBlockQuery(self: MarkdownRenderer, language: TSLanguage): Future[Option[TSQuery]] {.async.} =
    if self.blockQuery.isNone:
      self.blockQuery = await language.query("markdown_block_markers", BlockQuerySource)
    return self.blockQuery

  proc requestRender(self: MarkdownRenderer) =
    self.services.getServiceChecked(PlatformService).platform.requestRender()

  proc lineStartOf(text: string, index: int): int =
    var i = min(index, text.len)
    while i > 0 and text[i - 1] != '\n':
      dec i
    return i

  proc collectTable(node: TSNode, text: string): MarkdownTable =
    prof("markdown.collectTable")
    result.endByte = node.endByte
    for i in 0 ..< node.namedChildCount:
      let row = node.namedChild(i)
      if row.nodeType == "pipe_table_delimiter_row":
        for j in 0 ..< row.namedChildCount:
          let cell = row.namedChild(j)
          if cell.nodeType != "pipe_table_delimiter_cell":
            continue
          let marker = text[cell.startByte ..< cell.endByte].strip()
          result.alignments.add(
            if marker.startsWith(":") and marker.endsWith(":"): FlexJustifyCenter
            elif marker.endsWith(":"): FlexJustifyEnd
            else: FlexJustifyStart)
      elif row.nodeType in ["pipe_table_header", "pipe_table_row"]:
        var cells: seq[CellRange]
        var column = 0
        var leading = true
        row.withTreeCursor(c):
          if c.gotoFirstChild():
            while true:
              let child = c.currentNode
              if child.nodeType == "|":
                if not leading:
                  inc column
                leading = false
              elif child.nodeType == "pipe_table_cell":
                leading = false
                while cells.len <= column:
                  cells.add CellRange()
                cells[column] = CellRange(first: child.startByte, last: child.endByte)
              if not c.gotoNextSibling():
                break
        result.rows.add cells
    # GFM pads missing cells and discards body cells beyond the header width.
    for row in result.rows.mitems:
      row.setLen(result.alignments.len)

  proc collectCode(node: TSNode, text: string): MarkdownCode =
    result.endByte = node.endByte
    result.content = CellRange(first: node.startByte, last: node.endByte)
    if node.nodeType == "indented_code_block":
      result.indent = 4
      result.indented = true
    else:
      result.content = CellRange(first: node.endByte, last: node.endByte)
      var opening = ""
      var delimiterCount = 0
      for i in 0 ..< node.namedChildCount:
        let child = node.namedChild(i)
        if child.nodeType == "code_fence_content":
          result.content = CellRange(first: child.startByte, last: child.endByte)
        elif child.nodeType == "fenced_code_block_delimiter":
          inc delimiterCount
          if delimiterCount == 1:
            opening = text[child.startByte ..< child.endByte].strip()
            result.indent = child.startPoint.column
            var first = child.startByte
            while first < child.endByte and text[first] == ' ':
              inc result.indent
              inc first
          elif result.content.last > result.content.first:
            result.content.last = min(result.content.last, lineStartOf(text, child.startByte))
      # Some grammar versions include an EOF closing fence in code_fence_content.
      if delimiterCount == 1 and opening.len > 0 and result.content.last > result.content.first:
        var last = result.content.last
        if text[last - 1] == '\n':
          dec last
        let first = lineStartOf(text, last)
        var markerStart = first
        while markerStart < last and text[markerStart] == ' ':
          inc markerStart
        let closing = text[markerStart ..< last].strip(leading = false)
        if markerStart - first <= 3 and closing.len >= opening.len and
            closing.allCharsInSet({opening[0]}) and
            first >= result.content.first:
          result.content.last = first

  proc referenceLabel(text: string): string =
    var label = text.strip()
    if label.len >= 2 and label[0] == '[' and label[^1] == ']':
      label = label[1 ..< label.high]
    label.splitWhitespace().join(" ").toLowerAscii()

  proc styleLink(node: TSNode, text: string, references: HashSet[string],
      styles: var seq[uint8]) =
    prof("markdown.styleLink")
    var parent = node.parent
    while not parent.isNull:
      if parent.nodeType in ["image", "code_span"]:
        return
      parent = parent.parent
    let nodeType = node.nodeType
    var label = CellRange(first: node.startByte + 1, last: node.startByte + 1)
    if nodeType in ["uri_autolink", "email_autolink", "shortcut_link"]:
      label.last = node.endByte - 1
    var reference = ""
    if nodeType notin ["uri_autolink", "email_autolink"]:
      for i in 0 ..< node.namedChildCount:
        let child = node.namedChild(i)
        if child.nodeType == "link_text":
          label = CellRange(first: child.startByte, last: child.endByte)
        elif child.nodeType == "link_label":
          reference = referenceLabel(text[child.startByte ..< child.endByte])
      if nodeType != "inline_link":
        if reference.len == 0:
          reference = referenceLabel(text[label.first ..< label.last])
        if reference notin references:
          return
    for i in node.startByte ..< node.endByte:
      if i >= label.first and i < label.last:
        styles[i] = styles[i] or FlagLink
      else:
        styles[i] = styles[i] or FlagHidden

  proc collectStyles(e: Entry, snapshot: SyntaxMapSnapshot,
      inlineQuery: Option[TSQuery], blockQuery: TSQuery) =
    prof("markdown.collectStyles")
    var hasMarkdown = false
    for layer in snapshot.layers:
      if layer.language == "markdown" and layer.depth == 0 and not layer.tree.isNil:
        hasMarkdown = true
        break
    if not hasMarkdown:
      return
    if snapshot.rope.len != e.text.len or $snapshot.rope != e.text:
      return
    var styles = newSeq[uint8](e.text.len)
    var lines = initTable[int, LineInfo]()
    var tables = initTable[int, MarkdownTable]()
    var codeBlocks = initTable[int, MarkdownCode]()
    var quoteDepths = initTable[int, int]()
    let fullRange = TSRange(
      first: TSPoint(row: 0, column: 0),
      last: TSPoint(row: int.high, column: int.high))
    var arena = initArena(128 * 1024)

    template hide(node: TSNode) =
      for i in max(node.startByte, 0) ..< min(node.endByte, styles.len):
        styles[i] = styles[i] or FlagHidden

    var references = initHashSet[string]()
    var destinations = initTable[string, string]()
    var images = initTable[int, ImageLink]()
    for layer in snapshot.layers:
      if layer.language != "markdown" or layer.depth != 0 or layer.tree.isNil:
        continue
      for match in blockQuery.matches(layer.tree.root, fullRange, arena):
        for capture in match.captures:
          let node = capture.node
          if node.nodeType == "link_reference_definition":
            var label, destination: string
            for i in 0 ..< node.namedChildCount:
              let child = node.namedChild(i)
              if child.nodeType == "link_label":
                references.incl referenceLabel(e.text[child.startByte ..< child.endByte])
                label = referenceLabel(e.text[child.startByte ..< child.endByte])
              elif child.nodeType == "link_destination":
                destination = e.text[child.startByte ..< child.endByte]
            destinations[label] = destination
            node.hide()
      arena.restoreCheckpoint(0)

    for layer in snapshot.layers:
      if layer.tree.isNil:
        continue
      if layer.language == "markdown_inline" and inlineQuery.isSome:
        arena.restoreCheckpoint(0)
        for match in inlineQuery.get.matches(layer.tree.root, fullRange, arena):
          for capture in match.captures:
            let node = capture.node
            if node.nodeType == "image":
              var destination, label, description: string
              for i in 0 ..< node.namedChildCount:
                let child = node.namedChild(i)
                let value = e.text[child.startByte ..< child.endByte]
                case child.nodeType
                of "link_destination": destination = value
                of "link_label": label = referenceLabel(value)
                of "image_description": description = value
                else: discard
              if destination.len == 0:
                destination = destinations.getOrDefault(
                  if label.len > 0: label else: referenceLabel(description))
              if destination.len >= 2 and destination[0] == '<' and destination[^1] == '>':
                destination = destination[1 ..< destination.high]
              if destination.len > 0:
                images[node.startByte] = ImageLink(last: node.endByte, path: destination)
              continue
            if node.nodeType notin ["emphasis", "strong_emphasis", "code_span", "strikethrough"]:
              styleLink(node, e.text, references, styles)
              continue
            let flag = case node.nodeType
              of "strong_emphasis": FlagBold
              of "code_span": FlagCode
              of "strikethrough": FlagStrike
              else: FlagItalic
            for i in max(node.startByte, 0) ..< min(node.endByte, styles.len):
              styles[i] = styles[i] or flag
            node.withTreeCursor(c):
              if not c.gotoFirstChild():
                continue
              while true:
                let child = c.currentNode
                if child.nodeType.contains("delimiter"):
                  child.hide()
                if not c.gotoNextSibling():
                  break

      elif layer.language == "markdown" and layer.depth == 0:
        arena.restoreCheckpoint(0)
        for match in blockQuery.matches(layer.tree.root, fullRange, arena):
          for capture in match.captures:
            let node = capture.node
            let nodeType = node.nodeType
            if nodeType == "link_reference_definition":
              continue
            let lineStart = lineStartOf(e.text, node.startByte)
            if nodeType == "block_quote":
              var first = lineStart
              while first < node.endByte:
                quoteDepths[first] = quoteDepths.getOrDefault(first) + 1
                let last = e.text.find('\n', first)
                if last < 0:
                  break
                first = last + 1
              continue
            if nodeType == "block_quote_marker":
              node.hide()
              continue
            if nodeType == "block_continuation":
              var first = node.startByte
              for i in node.startByte ..< node.endByte:
                if e.text[i] == '>':
                  let last = if i + 1 < node.endByte and e.text[i + 1] == ' ': i + 2 else: i + 1
                  for j in first ..< last:
                    styles[j] = styles[j] or FlagHidden
                  first = last
              continue
            if nodeType == "thematic_break":
              lines[lineStart] = LineInfo(kind: RuleBlock)
              node.hide()
              continue
            if nodeType == "pipe_table":
              tables[lineStart] = collectTable(node, e.text)
              continue
            if nodeType in ["fenced_code_block", "indented_code_block"]:
              codeBlocks[lineStart] = collectCode(node, e.text)
              continue
            var info = lines.getOrDefault(lineStart)
            if nodeType.startsWith("atx_h"):
              info.kind = Heading
              info.level = ord(nodeType[5]) - ord('0')
              node.hide()
            elif nodeType == "list_marker_dot" or nodeType == "list_marker_parenthesis":
              info.kind = ListItem
              info.marker = e.text[node.startByte ..< node.endByte].strip()
              info.indent = node.startByte - lineStart
              node.hide()
            elif nodeType.startsWith("list_marker"):
              info.kind = ListItem
              info.indent = node.startByte - lineStart
              node.hide()
            elif nodeType == "task_list_marker_checked":
              info.checkbox = 2
              node.hide()
            elif nodeType == "task_list_marker_unchecked":
              info.checkbox = 1
              node.hide()
            lines[lineStart] = info

    e.styles = styles
    e.lines = lines
    e.tables = tables
    e.codeBlocks = codeBlocks
    e.quoteDepths = quoteDepths
    e.images = images
    e.blocksValid = false

  proc updateStyles(self: MarkdownRenderer, e: Entry) {.async.} =
    if e.updatingStyles:
      return
    e.updatingStyles = true
    defer: e.updatingStyles = false
    let language = getLoadedLanguage("markdown")
    if language.isNil:
      return
    let blockQuery = await self.getBlockQuery(language)
    if blockQuery.isNone:
      return
    var inlineQuery = TSQuery.none
    let inlineLanguage = getLoadedLanguage("markdown_inline")
    if not inlineLanguage.isNil:
      inlineQuery = await self.getInlineQuery(inlineLanguage)
    e.collectStyles(e.syntaxMap.snapshot, inlineQuery, blockQuery.get)
    if e.styles.len > 0:
      self.requestRender()

  proc attach(self: MarkdownRenderer, e: Entry) =
    e.syntaxMap.loadInjectionLanguage = proc(languageName: string) {.gcsafe, raises: [].} =
      asyncSpawn self.loadInjectionLanguage(e, languageName)
    discard e.syntaxMap.onParsed.subscribe(proc() =
      asyncSpawn self.updateStyles(e))
    e.syntaxMap.setLanguage(self.language, self.highlightQuery, self.injectionQuery, Rope.new(e.text))
    e.syntaxMap.reparse()

  proc loadLanguage(self: MarkdownRenderer) {.async.} =
    if self.languageLoading or self.languageReady:
      return
    self.languageLoading = true
    defer:
      self.languageLoading = false

    let language = await getTreesitterLanguage(self.vfs, "markdown")
    if language.isNone:
      log lvlError, "Failed to load markdown treesitter language"
      return
    let highlights = await language.get.queryFile(self.vfs, "highlights", "app://languages/markdown/queries/highlights.scm")
    let injections = await language.get.queryFile(self.vfs, "injections", "app://languages/markdown/queries/injections.scm", cacheOnFail = false)
    self.language = language.get
    self.highlightQuery = highlights.get(nil)
    self.injectionQuery = injections.get(nil)
    self.languageReady = true
    for e in self.entries.values:
      self.attach(e)

  proc evictOldEntries(self: MarkdownRenderer) =
    if self.entries.len > MaxCachedEntries:
      var toRemove: seq[string]
      for key, e in self.entries:
        if e.lastUsed < self.tick - MaxCachedEntries:
          var retained = false
          for stream in self.streams.values:
            if stream.displayed == e or stream.pending == e:
              retained = true
              break
          if not retained:
            toRemove.add key
      for key in toRemove:
        for image in self.entries[key].loadedImages.values:
          image.releaseImage()
        self.entries.del key

    if self.externalEntries.len > MaxCachedEntries:
      var toRemove: seq[int]
      for key, e in self.externalEntries:
        if e.lastUsed < self.tick - MaxCachedEntries:
          toRemove.add key
      for key in toRemove:
        for image in self.externalEntries[key].loadedImages.values:
          image.releaseImage()
        self.externalEntries.del key

  proc getExternalEntry(self: MarkdownRenderer, text: string, syntaxMap: SyntaxMap): Entry =
    prof("markdown.getExternalEntry")
    inc self.tick
    let key = cast[int](syntaxMap)
    var e = self.externalEntries.getOrDefault(key)
    if e == nil:
      self.evictOldEntries()
      e = Entry(syntaxMap: syntaxMap, text: text)
      self.externalEntries[key] = e
      discard syntaxMap.onParsed.subscribe(proc() =
        asyncSpawn self.updateStyles(e))
    elif e.text != text:
      # Offsets of the old styles don't apply to the new text.
      e.text = text
      e.styles = @[]
      e.lines.clear()
      e.tables.clear()
      e.codeBlocks.clear()
      e.quoteDepths.clear()
      e.images.clear()
      e.blocksValid = false
      for image in e.loadedImages.values:
        image.releaseImage()
      e.loadedImages.clear()
    if e.styles.len == 0:
      asyncSpawn self.updateStyles(e)
    e.lastUsed = self.tick
    return e

  proc getEntry(self: MarkdownRenderer, text: string): Entry =
    prof("markdown.getEntry")
    inc self.tick
    self.entries.withValue(text, existing):
      existing[].lastUsed = self.tick
      return existing[]

    self.evictOldEntries()
    let e = Entry(text: text, syntaxMap: newSyntaxMap(), lastUsed: self.tick)
    self.entries[text] = e
    if self.languageReady:
      self.attach(e)
    else:
      asyncSpawn self.loadLanguage()
    return e

  proc streamingEntry(self: MarkdownRenderer, text: string, key: StreamKey): Entry =
    inc self.tick
    if key notin self.streams:
      if self.streams.len >= MaxStreamingEntries:
        var oldest: StreamKey
        var oldestTick = int.high
        for candidate, stream in self.streams:
          if stream.lastUsed < oldestTick:
            oldest = candidate
            oldestTick = stream.lastUsed
        self.streams.del(oldest)
      self.streams[key] = StreamEntry()
    var stream = self.streams[key]
    stream.lastUsed = self.tick
    if stream.displayed != nil:
      stream.displayed.lastUsed = self.tick
    if stream.pending != nil:
      stream.pending.lastUsed = self.tick
      if stream.pending.styles.len > 0:
        if stream.displayed == nil or stream.displayed.text != text:
          stream.displayed = stream.pending
        stream.pending = nil
    if stream.pending == nil and (stream.displayed == nil or stream.displayed.text != text):
      stream.pending = self.getEntry(text)
      if stream.pending.styles.len > 0:
        stream.displayed = stream.pending
        stream.pending = nil
    result = stream.displayed
    self.streams[key] = stream

  proc wordsInRange(text: string, styles: seq[uint8], first, last: int,
      unescapePipes = false, images = initTable[int, ImageLink]()): seq[Word] =
    prof("markdown.wordsInRange")
    var word: Word
    var runText = ""
    var runFlags = 0'u8

    template endRun() =
      if runText.len > 0:
        word.add Run(text: runText, flags: runFlags)
        runText = ""

    template endWord() =
      endRun()
      if word.len > 0:
        result.add word
        word = @[]

    template space(spaceStyle: uint8) =
      # A space outside of an inline code span must not become part of the code run.
      if runText.len > 0:
        if (runFlags and FlagCode) != 0 and (spaceStyle and FlagCode) == 0:
          endRun()
          word.add Run(text: " ", flags: spaceStyle)
        else:
          runText.add ' '
        endWord()
      elif word.len > 0:
        if (word[^1].flags and FlagCode) != 0 and (spaceStyle and FlagCode) == 0:
          word.add Run(text: " ", flags: spaceStyle)
        else:
          word[^1].text.add ' '
        endWord()
      elif result.len > 0 and result[^1].len > 0 and result[^1][^1].imagePath.len > 0:
        result[^1][^1].text.add ' '

    var imageEnd = first
    var lastStyle = 0'u8
    for i in first ..< last:
      if i < imageEnd:
        continue
      if i in images and images[i].last <= last:
        endWord()
        let link = images[i]
        result.add @[Run(text: text[i ..< link.last], imagePath: link.path, image: link.image)]
        imageEnd = link.last
        continue
      let c = text[i]
      let flags = if i < styles.len: styles[i] else: 0'u8
      if (flags and FlagHidden) != 0:
        continue
      if unescapePipes and c == '\\' and i + 1 < last and text[i + 1] == '|':
        continue
      if c in {' ', '\t', '\r'}:
        space(flags and StyleMask)
        continue
      let style = flags and StyleMask
      if style != runFlags:
        endRun()
        runFlags = style
      runText.add c
      lastStyle = style
    space(lastStyle and not FlagCode)

  proc splitBlocks(text: string, styles: seq[uint8], lines: Table[int, LineInfo],
      tables: Table[int, MarkdownTable],
      codeBlocks = initTable[int, MarkdownCode](), quoteDepths = initTable[int, int](),
      firstByte = 0, lastByte = -1, quoteDepth = 0,
      images = initTable[int, ImageLink]()): seq[MdBlock] =
    prof("markdown.splitBlocks")
    var current: seq[Word]
    var currentInfo = LineInfo()

    template endParagraph() =
      if current.len > 0 or currentInfo.kind == ListItem:
        result.add MdBlock(info: currentInfo, words: current)
        current = @[]
      currentInfo = LineInfo()

    let limit = if lastByte < 0: text.len else: lastByte
    var lineStart = firstByte
    while lineStart < limit or (lineStart == limit and limit == text.len):
      if quoteDepths.getOrDefault(lineStart) > quoteDepth:
        endParagraph()
        var quoteEnd = lineStart
        while quoteEnd < limit and quoteDepths.getOrDefault(quoteEnd) > quoteDepth:
          let last = text.find('\n', quoteEnd)
          quoteEnd = if last < 0: limit else: min(last + 1, limit)
        result.add MdBlock(info: LineInfo(kind: QuoteBlock),
          children: splitBlocks(text, styles, lines, tables, codeBlocks, quoteDepths,
            lineStart, quoteEnd, quoteDepth + 1, images))
        lineStart = quoteEnd
        continue
      if lineStart in codeBlocks:
        endParagraph()
        let code = codeBlocks[lineStart]
        result.add MdBlock(info: LineInfo(kind: CodeBlock), code: code)
        lineStart = code.endByte
        while lineStart < text.len and lineStart > 0 and text[lineStart - 1] != '\n':
          inc lineStart
        continue
      if lineStart in tables:
        endParagraph()
        let table = tables[lineStart]
        var blk = MdBlock(info: LineInfo(kind: TableBlock), alignments: table.alignments)
        for row in table.rows:
          var cells: seq[seq[Word]]
          for cell in row:
            cells.add wordsInRange(text, styles, cell.first, cell.last, unescapePipes = true, images = images)
          blk.rows.add cells
        result.add blk
        lineStart = table.endByte
        while lineStart < text.len and lineStart > 0 and text[lineStart - 1] != '\n':
          inc lineStart
        continue

      var lineEnd = text.find('\n', lineStart)
      if lineEnd < 0 or lineEnd > limit:
        lineEnd = limit

      if lines.getOrDefault(lineStart).kind == RuleBlock:
        endParagraph()
        result.add MdBlock(info: LineInfo(kind: RuleBlock))
        lineStart = lineEnd + 1
        continue

      var blank = true
      for i in lineStart ..< lineEnd:
        if text[i] notin {' ', '\t', '\r'} and
            (i >= styles.len or (styles[i] and FlagHidden) == 0):
          blank = false
          break
      if lines.getOrDefault(lineStart).kind == ListItem:
        blank = false

      if blank:
        endParagraph()
      else:
        if lineStart in lines:
          endParagraph()
          currentInfo = lines[lineStart]
        current.add wordsInRange(text, styles, lineStart, lineEnd, images = images)
        if currentInfo.kind == Heading:
          endParagraph()

      lineStart = lineEnd + 1
    endParagraph()

  proc toTextFlags(flags: uint8): UiTextFlags =
    if (flags and FlagBold) != 0:
      result.incl UiTextFlag.Bold
    if (flags and FlagItalic) != 0:
      result.incl UiTextFlag.Italic
    if (flags and FlagStrike) != 0:
      result.incl UiTextFlag.Strikethrough

  proc layoutImage(b: var UiBuilder, nodeIdx: int, userData: int) =
    let node = b.frame.nodes[nodeIdx].addr
    let intrinsic = node.maxSize
    let parent = b.frame.nodes[node.parent].addr
    let padding = b.nodeStyle(parent).paddingX * 2
    let width = if parent.size.x > padding:
      min(intrinsic.x, max(1.0'f32, parent.size.x - padding))
    else:
      intrinsic.x
    let size = nuiMath.vec2(floor(width), round(width * intrinsic.y / intrinsic.x))
    if node.size != size:
      node.size = size
      parent.flags.incl PostProcessChildren
    b.frame.customCommands[node.commandsIndex - 1][0].size = size

  proc codeBackground(b: UiBuilder, syntaxTheme: Theme): UiColor =
    if syntaxTheme != nil and syntaxTheme.colors.hasKey("markdown-code.background"):
      let tint = syntaxTheme.colors["markdown-code.background"]
      return rgba(tint.r, tint.g, tint.b, tint.a)
    b.themeStyle(UiStyleIndexHeader)[].fillColor

  proc renderRun(b: var UiBuilder, run: Run, codeBackground: UiColor,
      scale = 1.0'f32, bold = false) =
    if run.image != nil and run.image.loaded and b.backendType != UiBackendType.Terminal:
      let image = run.image
      image.markVisible()
      b.node:
        b.debugName("markdown-image")
        discard b.size(image.width.float32, image.height.float32)
          .maxSize(image.width.float32, image.height.float32).customLayout(layoutImage)
        var commands = b.frame.arena[].allocArray(1, UiRenderCommand)
        commands[0] = UiRenderCommand(kind: CmdImage, imageId: image.image,
          size: nuiMath.vec2(image.width.float32, image.height.float32), uv1: nuiMath.vec2(1, 1),
          color: rgba(1, 1, 1, 1), samplerMode: TextureSamplerMode.Linear,
          premultipliedAlpha: true)
        discard b.customRenderCommands(commands)
        b.currentNode.flags.incl SnapCustomVertices
      return
    b.node:
      discard b.fit().textStyleIndex(int(UiStyleIndexDefaultText))
      let flags = if bold: run.flags or FlagBold else: run.flags
      if flags != 0:
        discard b.textFlags(flags.toTextFlags)
      if (flags and FlagCode) != 0:
        let mono = b.themeTextStyle(UiStyleIndexDefaultMono)
        discard b.fontId(mono.fontId).fontSize(mono.fontSize * scale)
        discard b.textColor(b.themeStyle(UiStyleIndexAccent)[].fillColor)
        if b.backendType != UiBackendType.Terminal:
          discard b.backgroundColor(codeBackground).cornerRadius(4)
          b.debugName("markdown-inline-code")
      elif scale != 1.0:
        discard b.fontSize(b.themeTextStyle(UiStyleIndexDefaultText).fontSize * scale)
      if (flags and FlagLink) != 0:
        b.debugName("markdown-link")
        discard b.focusable({FocusTabStop, FocusActivatable})
          .semanticRole(SemanticButton).semanticLabel(run.text)
        let semanticActivations = b.semanticActivateCount(b.currentNode.id)
        let activated = b.wasClicked() or b.wasFocusActivated() or semanticActivations > 0
        let hovered = b.wasHovered()
        var linkFlags = flags.toTextFlags
        linkFlags.incl UiTextFlag.Underline
        discard b.textFlags(linkFlags)
          .textColor(b.themeStyle(UiStyleIndexAccent)[].fillColor)
        if hovered or activated or b.wasPressed():
          discard b.fillBackground()
            .backgroundColor(b.themeStyle(UiStyleIndexButtonHover)[].fillColor)
      discard b.text(run.text)

  proc renderWords(b: var UiBuilder, words: seq[Word], codeBackground: UiColor,
      scale = 1.0'f32, bold = false) =
    prof("markdown.renderWords")
    for word in words:
      if word.len == 1:
        b.renderRun(word[0], codeBackground, scale, bold)
      else:
        # Keep the runs of one word together so wrapping only happens between words.
        # Align baselines since runs may use different fonts.
        b.node:
          discard b.fit().flexLayout().flexDirection(FlexDirectionRow).alignItems(FlexAlignBaseline)
          for run in word:
            b.renderRun(run, codeBackground, scale, bold)

  type
    InlineStyle = object
      fontId: UiFontId
      fontSize: float32
      flags: UiTextFlags
      color: UiColor
      colored: bool

  proc inlineRuns(words: seq[Word], bold: bool, runs: var seq[InlineRun]): bool =
    ## Merges the runs of all words by style. Returns false if there is something the inline
    ## layout can't place (loaded images).
    for word in words:
      for run in word:
        if run.image != nil and run.image.loaded:
          return false
        let flags = if bold: run.flags or FlagBold else: run.flags
        if runs.len > 0 and runs[^1].flags == flags:
          runs[^1].text.add run.text
        else:
          runs.add InlineRun(text: run.text, flags: flags)
    return true

  proc currentWidth(b: var UiBuilder): float32 =
    ## Width of the current node: known right away for fill nodes under a sized parent, otherwise
    ## the one from the previous frame.
    if SizeXKnown in b.currentNode.flags:
      return b.currentNode.size.x
    let previous = b.previousNodeIndex(b.currentNode.id)
    if previous >= 0:
      return b.previousFrame.nodes[previous].size.x
    return -1.0'f32

  proc pixelPadding(b: var UiBuilder, em: float32): float32 =
    ## Padding in multiples of the base font size, rounded to whole pixels.
    if b.backendType == UiBackendType.Terminal:
      return 0.0'f32
    return round(b.themeTextStyle(UiStyleIndexDefaultText).fontSize * em)

  proc canLayoutInline(b: UiBuilder, width: float32): bool =
    b.backendType != UiBackendType.Terminal and b.measureTextLayout != nil and width > 0

  proc inlineStyle(b: var UiBuilder, flags: uint8, scale: float32): InlineStyle =
    let text = b.themeTextStyle(UiStyleIndexDefaultText)
    result.fontId = text.fontId
    result.fontSize = text.fontSize * scale
    result.flags = flags.toTextFlags
    if (flags and FlagCode) != 0:
      let mono = b.themeTextStyle(UiStyleIndexDefaultMono)
      result.fontId = mono.fontId
      result.fontSize = mono.fontSize * scale
      result.color = b.themeStyle(UiStyleIndexAccent)[].fillColor
      result.colored = true
    if (flags and FlagLink) != 0:
      result.flags.incl UiTextFlag.Underline
      result.color = b.themeStyle(UiStyleIndexAccent)[].fillColor
      result.colored = true

  type
    InlineMetrics = object
      styles: seq[InlineStyle]
      lineHeight, ascent: float32

  proc inlineMetrics(b: var UiBuilder, runs: seq[InlineRun], scale: float32): InlineMetrics =
    result.styles = newSeqOfCap[InlineStyle](runs.len)
    var ascent = 0.0'f32
    var descent = 0.0'f32
    var fontSize = 0.0'f32
    for run in runs:
      let style = b.inlineStyle(run.flags, scale)
      let metrics = b.getTextArrangement("M", style.fontId, style.fontSize, -1.0'f32, style.flags)
      ascent = max(ascent, metrics.ascent)
      descent = min(descent, metrics.descent)
      fontSize = max(fontSize, style.fontSize)
      result.styles.add style
    var lineHeight = ascent - descent
    if lineHeight <= 0:
      # No font metrics available.
      ascent = result.styles[0].fontSize
      lineHeight = ascent * 1.25'f32
    let spacedHeight = max(lineHeight, fontSize * 1.4'f32)
    ascent += (spacedHeight - lineHeight) * 0.5'f32
    lineHeight = spacedHeight
    # Integer metrics so every line snaps to the pixel grid at the same scroll offsets.
    result.lineHeight = max(1.0'f32, round(lineHeight))
    result.ascent = round(ascent)

  proc selectionColor(b: var UiBuilder): UiColor =
    let c = b.themeStyle(UiStyleIndexAccent)[].fillColor
    rgba(c.r, c.g, c.b, 0.4'f32)

  proc selectedRange(sel: SelectionState, unit, length: int): tuple[first, last: int] =
    ## Selected byte range of a unit, empty if the selection isn't shown or doesn't cover it.
    if sel == nil or not sel.shown or unit < 0:
      return (0, 0)
    var a = sel.anchor
    var z = sel.head
    if (z.unit, z.offset) < (a.unit, a.offset):
      swap(a, z)
    if unit < a.unit or unit > z.unit:
      return (0, 0)
    let first = if unit == a.unit: a.offset else: 0
    let last = if unit == z.unit: z.offset else: length
    (first, last)

  proc caretAt(b: var UiBuilder, run: InlineRun, style: InlineStyle, width: float32,
      layout: UiTextLayoutOptions, emptyFirst: bool, offset: int): tuple[line: int, x: float32] =
    ## Line and x position of the caret at a byte offset of a run laid out with `layout`.
    if offset <= 0:
      return if emptyFirst: (1, 0.0'f32) else: (0, layout.firstLineOffset)
    let arrangement = b.getTextArrangement(run.text.toOpenArray(0, offset - 1), style.fontId,
      style.fontSize, width, style.flags, layout)
    (max(0, int(arrangement.numLines) - 1), arrangement.lastLineWidth)

  proc runOffsetAt(b: var UiBuilder, run: InlineRun, style: InlineStyle, width: float32,
      layout: UiTextLayoutOptions, emptyFirst: bool, line: int, x: float32): int =
    ## Byte offset in a run closest to position `x` of line `line` of the run.
    var bounds = @[0]
    for i in 1 .. run.text.len:
      if i == run.text.len or (run.text[i].uint8 and 0xC0'u8) != 0x80'u8:
        bounds.add i
    var lo = 0
    var hi = bounds.high
    while lo < hi:
      let mid = (lo + hi + 1) div 2
      let caret = b.caretAt(run, style, width, layout, emptyFirst, bounds[mid])
      if caret.line < line or (caret.line == line and caret.x <= x):
        lo = mid
      else:
        hi = mid - 1
    if lo < bounds.high:
      let before = b.caretAt(run, style, width, layout, emptyFirst, bounds[lo])
      let after = b.caretAt(run, style, width, layout, emptyFirst, bounds[lo + 1])
      let beforeX = if before.line == line: before.x else: 0.0'f32
      if after.line == line and x > (beforeX + after.x) * 0.5'f32:
        inc lo
    bounds[lo]

  proc inlineOffsetAt(b: var UiBuilder, runs: seq[InlineRun], scale, width, x, y: float32): int =
    ## Byte offset into the concatenated text of `runs` closest to a point in a paragraph laid
    ## out by `renderInline`.
    let metrics = b.inlineMetrics(runs, scale)
    let target = max(0, int(floor(y / metrics.lineHeight)))
    var line = 0
    var lineX = 0.0'f32
    var start = 0
    for i, run in runs:
      let style = metrics.styles[i]
      let layout = UiTextLayoutOptions(firstLineOffset: lineX, lineHeight: metrics.lineHeight,
        baseline: metrics.ascent)
      let arrangement = b.getTextArrangement(run.text, style.fontId, style.fontSize, width,
        style.flags, layout)
      let numLines = max(1, int(arrangement.numLines))
      let endX = arrangement.lastLineWidth
      let emptyFirst = numLines > 1 and arrangement.glyphs.len > 0 and
        arrangement.glyphs[0].pos.y > metrics.ascent + 0.5'f32
      let last = line + numLines - 1
      # A run that ends on the target line is continued by the next run, so only pointers up to
      # its end belong to it.
      if target < last or (target == last and (x <= endX or i == runs.high)):
        return start + b.runOffsetAt(run, style, width, layout, emptyFirst, max(0, target - line), x)
      line = last
      lineX = endX
      start += run.text.len
    start

  proc renderInline(b: var UiBuilder, runs: seq[InlineRun], scale, width: float32,
      codeBackground: UiColor, sel: SelectionState = nil, unit = -1): float32 =
    ## Lays out the runs as one wrapped paragraph in the current node, which must be `width` wide.
    ## Every run is a node covering the whole paragraph whose text starts where the previous run
    ## ended (`firstLineOffset`), so the text backend does all the wrapping. All runs share one
    ## line grid. Returns the paragraph height, or a negative value if nothing was built.
    ## If `unit` is set the paragraph is registered as selectable text of `sel`.
    prof("markdown.renderInline")
    let metrics = b.inlineMetrics(runs, scale)
    let styles = metrics.styles
    let lineHeight = metrics.lineHeight
    let ascent = metrics.ascent

    var unitLength = 0
    var selected = (first: 0, last: 0)
    if sel != nil and unit >= 0:
      sel.current.add SelUnitHit(unit: unit, nodeId: b.currentNode.id,
        nodeIndex: b.currentNodeIndex, width: width)
      if sel.shown:
        for run in runs:
          unitLength += run.text.len
        selected = sel.selectedRange(unit, unitLength)
    let highlight = selectionColor(b)
    var runStart = 0

    var line = 0
    var x = 0.0'f32
    for i, run in runs:
      let style = styles[i]
      let layout = UiTextLayoutOptions(firstLineOffset: x, lineHeight: lineHeight, baseline: ascent)
      let arrangement = b.getTextArrangement(run.text, style.fontId, style.fontSize, width,
        style.flags, layout)
      let numLines = max(1, int(arrangement.numLines))
      let endX = arrangement.lastLineWidth
      let emptyFirst = numLines > 1 and arrangement.glyphs.len > 0 and
        arrangement.glyphs[0].pos.y > ascent + 0.5'f32
      let top = line.float32 * lineHeight

      if (run.flags and FlagCode) != 0:
        for l in 0 ..< numLines:
          if l == 0 and emptyFirst:
            continue
          let x0 = if l == 0: x else: 0.0'f32
          let x1 = if l < arrangement.lineEnds.len: arrangement.lineEnds[l]
            elif l == numLines - 1: endX
            else: width
          if x1 > x0:
            b.node:
              b.debugName("markdown-inline-code")
              discard b.position(x0, top + l.float32 * lineHeight).size(x1 - x0, lineHeight)
                .noHover().backgroundColor(codeBackground).cornerRadius(4)

      let selFirst = clamp(selected.first - runStart, 0, run.text.len)
      let selLast = clamp(selected.last - runStart, 0, run.text.len)
      runStart += run.text.len
      if selLast > selFirst:
        let lineEnds = arrangement.lineEnds
        let start = b.caretAt(run, style, width, layout, emptyFirst, selFirst)
        let finish = b.caretAt(run, style, width, layout, emptyFirst, selLast)
        for l in start.line .. finish.line:
          let x0 = if l == start.line: start.x else: 0.0'f32
          let x1 = if l == finish.line: finish.x
            elif l < lineEnds.len: lineEnds[l]
            else: width
          if x1 > x0:
            b.node:
              b.debugName("markdown-selection")
              discard b.position(x0, top + l.float32 * lineHeight).size(x1 - x0, lineHeight)
                .noHover().backgroundColor(highlight)

      if (run.flags and FlagLink) != 0:
        # The text node overlaps other runs, so links get one hit node per line below the text.
        var first = true
        for l in 0 ..< numLines:
          if l == 0 and emptyFirst:
            continue
          let x0 = if l == 0: x else: 0.0'f32
          let x1 = if l == numLines - 1: endX else: width
          if x1 <= x0:
            continue
          b.node:
            b.debugName("markdown-link")
            discard b.position(x0, top + l.float32 * lineHeight).size(x1 - x0, lineHeight)
            if first:
              discard b.focusable({FocusTabStop, FocusActivatable})
                .semanticRole(SemanticButton).semanticLabel(run.text)
            var activated = b.wasClicked()
            if first:
              activated = activated or b.wasFocusActivated() or
                b.semanticActivateCount(b.currentNode.id) > 0
            if b.wasHovered() or activated or b.wasPressed():
              discard b.fillBackground()
                .backgroundColor(b.themeStyle(UiStyleIndexButtonHover)[].fillColor)
          first = false

      b.node:
        discard b.position(0, top).width(width).height(numLines.float32 * lineHeight)
          .wrapText().noHover().textStyleIndex(int(UiStyleIndexDefaultText))
        discard b.fontId(style.fontId).fontSize(style.fontSize).textFlags(style.flags)
        if style.colored:
          discard b.textColor(style.color)
        discard b.textLayout(layout).text(run.text)

      line += numLines - 1
      x = endX
    return (line + 1).float32 * lineHeight

  proc renderTable(b: var UiBuilder, blk: MdBlock, codeBackground: UiColor) =
    let terminal = b.backendType == UiBackendType.Terminal
    let borderColor = b.themeStyle(UiStyleIndexPanel)[].borderColor
    b.node:
      b.debugName("markdown-table")
      discard b.fillX().fitY().gridLayout().gridGaps(0, 0)
      # The table draws the left/top border and each cell its right/bottom one, so shared edges
      # are a single pixel. Columns have whole pixel widths so the borders stay pixel aligned.
      var columns = newSeq[UiGridTrack](blk.alignments.len)
      let tableWidth = b.currentWidth()
      if not terminal:
        discard b.borderWidths(1, 1, 0, 0).borderColor(borderColor).snapRect()
      if not terminal and tableWidth > 0 and columns.len > 0:
        let inner = floor(tableWidth) - 1.0'f32
        let base = max(1.0'f32, floor(inner / columns.len.float32))
        for i in 0 ..< columns.len:
          columns[i] = gridPx(if i == columns.high: max(1.0'f32, inner - base * (columns.len - 1).float32) else: base)
      else:
        for column in columns.mitems:
          column = gridFr(1)
      discard b.gridTemplateColumns(columns)
      # Cell content widths derived from the columns, so the layout doesn't depend on the previous
      # frame (blocks that just entered the viewport have none).
      let cellPadding = b.pixelPadding(4.0'f32 / 18.0'f32)
      let fixedColumns = not terminal and tableWidth > 0 and columns.len > 0
      for rowIndex, row in blk.rows:
        for columnIndex, words in row:
          b.node:
            b.debugName("markdown-table-cell")
            discard b.fitY().fillBackground()
              .styleIndex(if rowIndex == 0: UiStyleIndexHeader else: UiStyleIndexPanel)
              .cornerRadius(0)
              .padding(b.pixelPadding(4.0'f32 / 18.0'f32))
              .borderWidths(0, 0, if terminal: 0.0'f32 else: 1.0'f32, if terminal: 0.0'f32 else: 1.0'f32)
              .borderColor(borderColor).snapRect()
            discard b.minHeight(round(b.themeTextStyle(UiStyleIndexDefaultText).fontSize))
            b.node:
              var width = -1.0'f32
              if fixedColumns and columnIndex < columns.len:
                let inner = floor(tableWidth) - 1.0'f32
                let base = max(1.0'f32, floor(inner / columns.len.float32))
                let columnWidth = if columnIndex == columns.high: max(1.0'f32, inner - base * (columns.len - 1).float32) else: base
                width = max(1.0'f32, columnWidth - 2 * cellPadding - 1.0'f32)
                discard b.width(width)
              else:
                discard b.fillX()
                width = b.currentWidth()
              var runs: seq[InlineRun]
              var height = -1.0'f32
              if blk.alignments[columnIndex] == FlexJustifyStart and b.canLayoutInline(width) and
                  inlineRuns(words, rowIndex == 0, runs) and runs.len > 0:
                height = b.renderInline(runs, 1.0'f32, width, codeBackground)
              if height >= 0:
                discard b.height(height)
              else:
                discard b.fitY().flexLayout().flexDirection(FlexDirectionRow)
                  .flexWrap(FlexWrap).alignItems(FlexAlignBaseline)
                  .justifyContent(blk.alignments[columnIndex]).backendGap(0, 0)
                b.renderWords(words, codeBackground, bold = rowIndex == 0)

  proc codeLines(text: string, code: MarkdownCode, styles: seq[uint8] = @[]): seq[CellRange] =
    prof("markdown.codeLines")
    var first = code.content.first
    while first < code.content.last:
      var last = text.find('\n', first)
      if last < 0 or last > code.content.last:
        last = code.content.last
      var start = first
      while start < last and start < styles.len and (styles[start] and FlagHidden) != 0:
        inc start
      # The parser already excludes indentation before the content node itself.
      if first != code.content.first or first == lineStartOf(text, first):
        var columns = 0
        while start < last and columns < code.indent:
          if text[start] == ' ':
            inc columns
          elif text[start] == '\t':
            columns += 4 - columns mod 4
          else:
            break
          inc start
      var finish = last
      if finish > start and text[finish - 1] == '\r':
        dec finish
      result.add CellRange(first: start, last: finish)
      first = last + 1
    if code.indented:
      while result.len > 0 and text[result[^1].first ..< result[^1].last].strip().len == 0:
        result.setLen(result.len - 1)
    if result.len == 0:
      result.add CellRange(first: first, last: first)

  proc expandTabs(line: string): string =
    ## Replaces tabs with spaces the same way the code block renders them.
    var column = 0
    for ch in line:
      if ch == '\t':
        let spaces = 4 - column mod 4
        result.add ' '.repeat(spaces)
        column += spaces
      else:
        result.add ch
        if (ch.uint8 and 0xC0'u8) != 0x80'u8:
          inc column

  proc runeCount(text: string, first, last: int): int =
    for i in first ..< last:
      if (text[i].uint8 and 0xC0'u8) != 0x80'u8:
        inc result

  proc codeLineHeightOf(b: var UiBuilder): float32 =
    let mono = b.themeTextStyle(UiStyleIndexDefaultMono)[]
    result = round(mono.fontSize)
    if b.backendType != UiBackendType.Terminal:
      let metrics = b.getTextArrangement("M", mono.fontId, mono.fontSize, -1.0'f32, {})
      result = max(result, ceil(metrics.ascent - metrics.descent))

  proc codeCharWidth(b: var UiBuilder): float32 =
    let mono = b.themeTextStyle(UiStyleIndexDefaultMono)[]
    max(1.0'f32, b.getTextArrangement("M", mono.fontId, mono.fontSize, -1.0'f32, {}).size.x)

  proc codeOffsetAt(b: var UiBuilder, text: string, x, y: float32): int =
    ## Byte offset into the text of a code unit closest to a point in the code block's node.
    let padding = b.pixelPadding(6.0'f32 / 18.0'f32)
    let row = max(0, int(floor((y - padding) / b.codeLineHeightOf())))
    let column = max(0, int(round((x - padding) / b.codeCharWidth())))
    var start = 0
    var current = 0
    while true:
      let newline = text.find('\n', start)
      if current == row or newline < 0:
        let stop = if newline < 0: text.len else: newline
        var position = start
        var columns = 0
        let target = if current == row: column else: int.high
        while position < stop and columns < target:
          inc position
          while position < stop and (text[position].uint8 and 0xC0'u8) == 0x80'u8:
            inc position
          inc columns
        return position
      start = newline + 1
      inc current

  proc renderCode(b: var UiBuilder, text: string, code: MarkdownCode,
      syntaxMap: SyntaxMap, syntaxTheme: Theme, styles: seq[uint8],
      sel: SelectionState = nil, unit = -1) =
    prof("markdown.renderCode")
    var arena = initArena(128 * 1024)
    var highlighter = Highlighter.none
    if syntaxMap != nil and syntaxTheme != nil:
      highlighter = Highlighter.init(syntaxMap).some
    let content = syntaxMap.snapshot.rope
    var iter = StyledChunkIterator.init(content, arena.addr, highlighter, syntaxTheme)
    let mono = b.themeTextStyle(UiStyleIndexDefaultMono)[]
    let foreground = mono.textColor
    let defaultColor = chroma.color(foreground.r, foreground.g, foreground.b, foreground.a)
    iter.setThemeColors(defaultColor, defaultColor, defaultColor, defaultColor, defaultColor, @[])
    iter.seek(content.offsetToPoint(code.content.first))
    var chunk = iter.next()
    let codeLineHeight = b.codeLineHeightOf()
    b.layoutVertical:
      b.debugName("markdown-code")
      discard b.fillX().fitY().styleIndex(UiStyleIndexHeader).fillBackground()
        .padding(b.pixelPadding(6.0'f32 / 18.0'f32)).gap(0).maskChildren().snapRect()
      discard b.backgroundColor(b.codeBackground(syntaxTheme))
      if sel != nil and unit >= 0:
        sel.current.add SelUnitHit(unit: unit, nodeId: b.currentNode.id,
          nodeIndex: b.currentNodeIndex, width: b.currentNode.size.x)
      var selected = (first: 0, last: 0)
      if sel != nil and sel.shown and unit >= 0:
        selected = sel.selectedRange(unit, int.high)
      let tracking = selected.last > selected.first
      let charWidth = if tracking: b.codeCharWidth() else: 0.0'f32
      let highlight = selectionColor(b)
      var unitOffset = 0
      for line in codeLines(text, code, styles):
        let start = content.offsetToPoint(line.first)
        let finish = content.offsetToPoint(line.last)
        var selectedColumns = (first: 0, last: 0)
        if tracking:
          let lineText = expandTabs(text[line.first ..< line.last])
          let a = clamp(selected.first - unitOffset, 0, lineText.len)
          let z = clamp(selected.last - unitOffset, 0, lineText.len)
          if z > a:
            selectedColumns = (runeCount(lineText, 0, a), runeCount(lineText, 0, z))
          unitOffset += lineText.len + 1

        template buildLine() =
          b.layoutHorizontal:
            b.debugName("markdown-code-line")
            discard b.fillX().height(codeLineHeight).gap(0)
            var column = 0
            while chunk.isSome:
              let styled = chunk.get
              if styled.point.row > start.row or styled.point >= finish:
                break
              if styled.endPoint > start:
                let a = max(start.column.int - styled.point.column.int, 0)
                let z = min(finish.column.int - styled.point.column.int, styled.len)
                if z > a:
                  var value = ""
                  for ch in styled.toOpenArray.toOpenArray(a, z - 1):
                    if ch == '\t':
                      let spaces = 4 - column mod 4
                      value.add ' '.repeat(spaces)
                      column += spaces
                    else:
                      value.add ch
                      if (ch.uint8 and 0xC0'u8) != 0x80'u8:
                        inc column
                  var flags: UiTextFlags
                  if theme.Bold in styled.fontStyle:
                    flags.incl UiTextFlag.Bold
                  if theme.Italic in styled.fontStyle:
                    flags.incl UiTextFlag.Italic
                  if theme.Underline in styled.fontStyle:
                    flags.incl UiTextFlag.Underline
                  let c = styled.color
                  b.node:
                    discard b.fit().textStyleIndex(int(UiStyleIndexDefaultMono))
                      .textFlags(flags).textColor(rgba(c.r, c.g, c.b, c.a)).text(value)
              chunk = iter.next()

        if selectedColumns.last > selectedColumns.first:
          b.node:
            b.debugName("markdown-code-selected-line")
            discard b.fillX().height(codeLineHeight)
            b.node:
              b.debugName("markdown-selection")
              discard b.position(selectedColumns.first.float32 * charWidth, 0)
                .size((selectedColumns.last - selectedColumns.first).float32 * charWidth,
                  codeLineHeight).noHover().backgroundColor(highlight)
            buildLine()
        else:
          buildLine()

  proc assignUnits(blocks: var seq[MdBlock], units: var seq[SelUnit], text: string,
      styles: seq[uint8], previousWasList: var bool) =
    ## Numbers the selectable blocks in document order and records their text.
    for blk in blocks.mitems:
      case blk.info.kind
      of Paragraph, Heading, ListItem:
        let isList = blk.info.kind == ListItem
        var unit = SelUnit(kind: SelInline, scale: 1.0'f32,
          separator: if isList and previousWasList: "\n" else: "\n\n")
        if blk.info.kind == Heading:
          unit.scale = HeadingScales[clamp(blk.info.level, 1, 6) - 1]
        var runs: seq[InlineRun]
        if inlineRuns(blk.words, blk.info.kind == Heading, runs):
          while runs.len > 0:
            runs[^1].text.removeSuffix(' ')
            if runs[^1].text.len > 0:
              break
            runs.setLen(runs.len - 1)
        if runs.len > 0:
          for run in runs:
            unit.text.add run.text
          unit.runs = runs
          if isList:
            unit.lead = if blk.info.marker.len > 0: blk.info.marker & " "
              elif blk.info.checkbox == 0: "• "
              else: ""
            if blk.info.checkbox != 0:
              unit.lead.add(if blk.info.checkbox == 2: "[x] " else: "[ ] ")
          blk.unit = units.len
          units.add unit
        previousWasList = isList
      of CodeBlock:
        var lines: seq[string]
        for line in codeLines(text, blk.code, styles):
          lines.add expandTabs(text[line.first ..< line.last])
        blk.unit = units.len
        units.add SelUnit(kind: SelCode, text: lines.join("\n"), separator: "\n\n")
        previousWasList = false
      of QuoteBlock:
        assignUnits(blk.children, units, text, styles, previousWasList)
      of TableBlock, RuleBlock:
        previousWasList = false

  proc renderBlocks(b: var UiBuilder, blocks: seq[MdBlock], text: string,
      syntaxMap: SyntaxMap, syntaxTheme: Theme, styles: seq[uint8],
      sel: SelectionState) {.gcsafe, raises: [].}

  proc renderBlock(b: var UiBuilder, blk: MdBlock, text: string,
      syntaxMap: SyntaxMap, syntaxTheme: Theme, styles: seq[uint8],
      sel: SelectionState) {.gcsafe, raises: [].} =
    ## Always creates exactly one top-level node, which the geometry cache relies on.
    let info = blk.info
    let codeBackground = b.codeBackground(syntaxTheme)
    case info.kind
    of RuleBlock:
      b.node:
        b.debugName("markdown-rule")
        discard b.fillX().height(if b.backendType == UiBackendType.Terminal: 1.0'f32
          else: max(1.0'f32, round(b.themeStyle(UiStyleIndexPanel)[].borderWidth)))
          .fillBackground().backgroundColor(b.themeStyle(UiStyleIndexPanel)[].borderColor).snapRect()
    of QuoteBlock:
      b.node:
        b.debugName("markdown-quote")
        discard b.fillX().fitY().styleIndex(UiStyleIndexPanel).fillBackground()
          .padding(b.pixelPadding(6.0'f32 / 18.0'f32)).snapRect()
          .borderWidths(if b.backendType == UiBackendType.Terminal: 1.0'f32 else: 3.0'f32,
            0, 0, 0).borderColor(b.themeStyle(UiStyleIndexAccent)[].fillColor)
        b.renderBlocks(blk.children, text, syntaxMap, syntaxTheme, styles, sel)
    of CodeBlock:
      b.renderCode(text, blk.code, syntaxMap, syntaxTheme, styles, sel, blk.unit)
    of TableBlock:
      b.renderTable(blk, codeBackground)
    of Paragraph, Heading:
      b.node:
        discard b.fillX().fitY().layout(LayoutVertical).backendGap(0, 0)
        if info.kind == Heading:
          discard b.paddingY(if b.backendType == UiBackendType.Terminal: 1.0'f32
            else: round(b.themeTextStyle(UiStyleIndexDefaultText).fontSize * 0.6'f32))
        b.node:
          discard b.fillX()
          let width = b.currentWidth()
          var runs: seq[InlineRun]
          var height = -1.0'f32
          if b.canLayoutInline(width) and inlineRuns(blk.words, info.kind == Heading, runs):
            let scale = if info.kind == Heading: HeadingScales[clamp(info.level, 1, 6) - 1] else: 1.0'f32
            height = b.renderInline(runs, scale, width, codeBackground, sel, blk.unit)
          if height >= 0:
            discard b.height(height)
          else:
            discard b.fitY().flexLayout().flexDirection(FlexDirectionRow)
              .flexWrap(FlexWrap).alignItems(FlexAlignBaseline).backendGap(0, 0)
            if b.backendType != UiBackendType.Terminal:
              discard b.rowGap(round(b.themeTextStyle(UiStyleIndexDefaultText).fontSize * 0.4'f32))
            if info.kind == Heading:
              b.renderWords(blk.words, codeBackground, HeadingScales[clamp(info.level, 1, 6) - 1], bold = true)
            else:
              b.renderWords(blk.words, codeBackground)
            if b.backendType != UiBackendType.Terminal:
              # Flex lines get fractional heights from font metrics, which would offset later blocks.
              discard b.fitY(false).height(ceil(b.currentNode.size.y))
        if info.kind == Heading and info.level <= 2:
          b.node:
            b.debugName("markdown-heading-rule")
            discard b.fillX().height(if b.backendType == UiBackendType.Terminal: 1.0'f32
              else: max(1.0'f32, round(b.themeStyle(UiStyleIndexPanel)[].borderWidth)))
              .backgroundColor(b.themeStyle(UiStyleIndexPanel)[].borderColor).snapRect()
    of ListItem:
      b.node:
        discard b.fillX()
        let width = b.currentWidth()
        let indentWidth = if b.backendType == UiBackendType.Terminal: 1.0'f32 else: ListIndentWidth
        let indent = (info.indent.float32 + 1) * indentWidth
        var markerText = if info.marker.len > 0: info.marker & " "
          elif info.checkbox == 0: "• "
          else: ""
        if info.checkbox != 0:
          markerText.add(if info.checkbox == 2: "[x] " else: "[ ] ")
        let marker = Run(text: markerText, flags: 0)
        var runs: seq[InlineRun]
        var height = -1.0'f32
        if b.canLayoutInline(width) and inlineRuns(blk.words, false, runs) and runs.len > 0:
          let style = b.inlineStyle(marker.flags, 1.0'f32)
          let markerSize = b.getTextArrangement(marker.text, style.fontId, style.fontSize,
            -1.0'f32, style.flags).size
          let contentX = indent + markerSize.x
          let contentWidth = width - contentX
          if contentWidth >= 1.0'f32:
            b.node:
              discard b.position(indent, 0).fit()
              b.renderRun(marker, codeBackground)
            var contentHeight = -1.0'f32
            b.node:
              discard b.position(contentX, 0).width(contentWidth)
              contentHeight = b.renderInline(runs, 1.0'f32, contentWidth, codeBackground, sel, blk.unit)
              if contentHeight >= 0:
                discard b.height(contentHeight)
            if contentHeight >= 0:
              height = max(contentHeight, ceil(markerSize.y))
        if height >= 0:
          discard b.height(height)
        else:
          discard b.fitY().flexLayout().flexDirection(FlexDirectionRow)
          b.node:
            discard b.size(indent, 1)
          b.renderRun(marker, codeBackground)
          b.node:
            discard b.fitY().flex(1, 1, 0).flexLayout().flexDirection(FlexDirectionRow)
              .flexWrap(FlexWrap).alignItems(FlexAlignBaseline).backendGap(0, 0)
            if b.backendType != UiBackendType.Terminal:
              discard b.rowGap(b.themeTextStyle(UiStyleIndexDefaultText).fontSize * 0.4'f32)
            b.renderWords(blk.words, codeBackground)

  proc renderBlocks(b: var UiBuilder, blocks: seq[MdBlock], text: string,
      syntaxMap: SyntaxMap, syntaxTheme: Theme, styles: seq[uint8],
      sel: SelectionState) {.gcsafe, raises: [].} =
    prof("markdown.renderBlocks")
    b.layoutVertical("markdown"):
      discard b.fillX().fitY().backendGap(8, 0)
      for blk in blocks:
        b.renderBlock(blk, text, syntaxMap, syntaxTheme, styles, sel)

  proc visibleRangeY(b: var UiBuilder, nodeId: UiNodeId, nodeIndex: int): Option[tuple[first, last: float32]] {.raises: [].} =
    ## Visible y-range in the local space of last frame's node, after intersecting the masks of
    ## all its ancestors with the viewport.
    let frame = b.previousFrame.addr
    let origin = b.absoluteNodePosPrev(nodeId, nodeIndex)
    var top = 0.0'f32
    var bottom = b.frameCtx.viewportSize.y
    var current = int(frame.nodes[nodeIndex].parent)
    while current >= 0 and current < frame.nodes.len:
      let n = frame.nodes[current].addr
      if MaskChildren in n.flags:
        let pos = b.absoluteNodePosPrev(n.id, current)
        let style = b.nodeStyle(n)
        top = max(top, pos.y + style.paddingY)
        bottom = min(bottom, pos.y + n.size.y - style.paddingY)
      current = int(n.parent)
    if bottom <= top:
      return none(tuple[first, last: float32])
    return some((first: top - origin.y, last: bottom - origin.y))

  proc layoutSignature(b: UiBuilder, entry: Entry): int {.raises: [].} =
    ## Everything except the width that changes the size of the laid out blocks.
    prof("markdown.layoutSignature")
    let text = b.themeTextStyle(UiStyleIndexDefaultText)
    let mono = b.themeTextStyle(UiStyleIndexDefaultMono)
    var loaded = 0
    for link in entry.images.values:
      if link.image != nil and link.image.loaded:
        inc loaded
    var h: Hash = 0
    h = h !& hash(cast[int](entry))
    h = h !& hash(entry.revision)
    h = h !& hash(loaded)
    h = h !& hash(float(text.fontSize)) !& hash(int(text.fontId))
    h = h !& hash(float(mono.fontSize)) !& hash(int(mono.fontId))
    h = h !& hash(float(b.fontScale))
    h = h !& hash(ord(b.backendType))
    return !$h

  proc renderRoot(self: MarkdownRenderer, b: var UiBuilder, entry: Entry,
      syntaxTheme: Theme, sel: SelectionState) {.gcsafe, raises: [].} =
    ## Renders the top level blocks. Once the geometry of a fully built frame is known, later
    ## frames with the same width reserve the final height and only build the blocks that
    ## intersect the viewport (positions come from the previous frame, with some overscan).
    prof("markdown.renderRoot")
    let blocks {.cursor.} = entry.blocks
    if blocks.len < MinCulledBlocks:
      b.renderBlocks(blocks, entry.text, entry.syntaxMap, syntaxTheme, entry.styles, sel)
      return

    let signature = b.layoutSignature(entry)
    b.node("markdown"):
      discard b.fillX()
      let id = b.currentNode.id
      let key = id.uint64
      let previous = b.previousNodeIndex(id)
      let width = if SizeXKnown in b.currentNode.flags: b.currentNode.size.x else: -1.0'f32

      var geometry = self.geometries.getOrDefault(key)
      if geometry == nil:
        geometry = Geometry()
        self.geometries[key] = geometry
      geometry.lastUsed = self.tick

      if previous >= 0 and geometry.lastFull and geometry.lastSignature == signature and
          b.previousFrame.nodes[previous].size.x == geometry.lastWidth:
        var childCount = 0
        for _ in b.children(previous, b.previousFrame.addr):
          inc childCount
        if childCount == blocks.len:
          let root = b.previousFrame.nodes[previous].addr
          # Layout can take a couple of frames to settle (it may depend on the previous frame), so
          # the geometry is only trusted once two consecutive full frames agree.
          var tops, heights: seq[float32]
          for child in b.children(previous, b.previousFrame.addr):
            let n = b.previousFrame.nodes[child].addr
            tops.add n.pos.y
            heights.add n.size.y
          let stable = geometry.signature == signature and geometry.height == root.size.y and
            geometry.tops == tops and geometry.heights == heights
          geometry.signature = signature
          geometry.width = root.size.x
          geometry.height = root.size.y
          geometry.tops = tops
          geometry.heights = heights
          geometry.valid = stable

      var visible = none(tuple[first, last: float32])
      let culled = geometry.valid and geometry.signature == signature and previous >= 0 and
        width > 0 and abs(geometry.width - width) < 0.5'f32 and
        geometry.tops.len == blocks.len
      if culled:
        visible = b.visibleRangeY(id, previous)

      geometry.lastFull = not culled
      geometry.lastSignature = signature
      geometry.lastWidth = width

      if culled:
        b.debugName("markdown-culled")
        discard b.height(geometry.height)
        if visible.isSome:
          let margin = max(CullOverscan, (visible.get.last - visible.get.first) * 0.5'f32)
          let first = visible.get.first - margin
          let last = visible.get.last + margin
          for i, blk in blocks:
            if geometry.tops[i] + geometry.heights[i] < first or geometry.tops[i] > last:
              continue
            b.node(uint64(i)):
              discard b.position(0, geometry.tops[i]).fillX().fitY()
              b.renderBlock(blk, entry.text, entry.syntaxMap, syntaxTheme, entry.styles, sel)
      else:
        discard b.fitY().layout(LayoutVertical).backendGap(8, 0)
        for blk in blocks:
          b.renderBlock(blk, entry.text, entry.syntaxMap, syntaxTheme, entry.styles, sel)

    if self.geometries.len > MaxGeometries:
      var stale: seq[uint64]
      for key, geometry in self.geometries:
        if geometry.lastUsed < self.tick - MaxGeometries:
          stale.add key
      for key in stale:
        self.geometries.del key

  proc selectionHit(b: var UiBuilder, sel: SelectionState, entry: Entry,
      mouse: nuiMath.Vec2): Option[SelPoint] =
    ## Text position under the pointer, using the units built in the last frame. Pointers outside of
    ## all units snap to the closest one.
    var best = -1
    var bestDistance = float32.high
    var bestX = 0.0'f32
    var bestY = 0.0'f32
    var bestHeight = 0.0'f32
    for i, hit in sel.last:
      if hit.unit >= entry.units.len:
        continue
      let index = b.previousNodeIndex(hit.nodeId, hit.nodeIndex)
      if index < 0:
        continue
      let pos = b.absoluteNodePosPrev(hit.nodeId, index)
      let size = b.previousFrame.nodes[index].size
      let distance = if mouse.y < pos.y: pos.y - mouse.y
        elif mouse.y >= pos.y + size.y: mouse.y - (pos.y + size.y) + 1.0'f32
        else: 0.0'f32
      if distance < bestDistance:
        best = i
        bestDistance = distance
        bestX = pos.x
        bestY = pos.y
        bestHeight = size.y
    if best < 0:
      return none(SelPoint)
    let hit = sel.last[best]
    let unit {.cursor.} = entry.units[hit.unit]
    let x = mouse.x - bestX
    let y = clamp(mouse.y - bestY, 0.0'f32, max(0.0'f32, bestHeight - 1.0'f32))
    let offset = case unit.kind
      of SelInline: b.inlineOffsetAt(unit.runs, unit.scale, hit.width, x, y)
      of SelCode: b.codeOffsetAt(unit.text, x, y)
    some(SelPoint(unit: hit.unit, offset: offset))

  proc wordRange(text: string, offset: int): tuple[first, last: int] =
    template isWord(c: char): bool = c in {'a'..'z', 'A'..'Z', '0'..'9', '_'} or c.uint8 >= 0x80'u8
    var first = clamp(offset, 0, text.len)
    var last = first
    if (first < text.len and isWord(text[first])) or (first > 0 and isWord(text[first - 1])):
      while first > 0 and isWord(text[first - 1]):
        dec first
      while last < text.len and isWord(text[last]):
        inc last
    elif last < text.len:
      inc last
    (first, last)

  proc selectedText(entry: Entry, sel: SelectionState): string =
    var a = sel.anchor
    var z = sel.head
    if (z.unit, z.offset) < (a.unit, a.offset):
      swap(a, z)
    for index in max(a.unit, 0) .. min(z.unit, entry.units.high):
      let unit {.cursor.} = entry.units[index]
      let first = if index == a.unit: clamp(a.offset, 0, unit.text.len) else: 0
      let last = if index == z.unit: clamp(z.offset, 0, unit.text.len) else: unit.text.len
      if last <= first and index != a.unit:
        continue
      if result.len > 0:
        result.add unit.separator
      if first == 0:
        result.add unit.lead
      if last > first:
        result.add unit.text[first ..< last]

  proc clearSelection(sel: SelectionState) =
    sel.anchor = SelPoint()
    sel.head = SelPoint()
    sel.selecting = false

  proc dragTo(sel: SelectionState, entry: Entry, point: SelPoint) =
    ## Extends the selection that started with the click in `sel.origin` to a point, by characters,
    ## words or whole blocks depending on the number of clicks.
    let before = (point.unit, point.offset) < (sel.origin.first.unit, sel.origin.first.offset)
    case sel.mode
    of SelectChars:
      sel.head = point
    of SelectWords:
      let range = wordRange(entry.units[point.unit].text, point.offset)
      if before:
        sel.anchor = sel.origin.last
        sel.head = SelPoint(unit: point.unit, offset: range.first)
      else:
        sel.anchor = sel.origin.first
        sel.head = SelPoint(unit: point.unit, offset: range.last)
    of SelectBlocks:
      if point.unit < sel.origin.first.unit:
        sel.anchor = sel.origin.last
        sel.head = SelPoint(unit: point.unit, offset: 0)
      elif point.unit > sel.origin.last.unit:
        sel.anchor = sel.origin.first
        sel.head = SelPoint(unit: point.unit, offset: entry.units[point.unit].text.len)
      else:
        sel.anchor = sel.origin.first
        sel.head = sel.origin.last

  proc handleSelectionEvents(b: var UiBuilder, sel: SelectionState, entry: Entry) =
    ## Pointer and keyboard handling of the current node, which wraps the markdown.
    let id = b.currentNode.id
    for pending in b.frameEvents():
      if pending.kind == ueMouseDown and pending.button == MouseLeft and id notin pending.path:
        sel.clearSelection()
        if b.focusedNode == id:
          b.clearFocus()
    var ev = UiEvent()
    while b.pollEvent({ueMouseDown, ueMouseMove, ueMouseUp, ueKeyDown}, ev):
      case ev.kind
      of ueMouseDown:
        if ev.button != MouseLeft:
          continue
        b.requestFocus()
        let hit = b.selectionHit(sel, entry, ev.mouse)
        if hit.isNone:
          continue
        let point = hit.get
        sel.mode = case ev.clickCount
          of 2: SelectWords
          of 3 .. uint8.high: SelectBlocks
          else: SelectChars
        sel.anchor = point
        sel.head = point
        case sel.mode
        of SelectWords:
          let range = wordRange(entry.units[point.unit].text, point.offset)
          sel.anchor = SelPoint(unit: point.unit, offset: range.first)
          sel.head = SelPoint(unit: point.unit, offset: range.last)
        of SelectBlocks:
          sel.anchor = SelPoint(unit: point.unit, offset: 0)
          sel.head = SelPoint(unit: point.unit, offset: entry.units[point.unit].text.len)
        of SelectChars:
          discard
        sel.origin = (sel.anchor, sel.head)
        sel.selecting = true
      of ueMouseMove:
        if ev.captured and sel.selecting:
          let hit = b.selectionHit(sel, entry, ev.mouse)
          if hit.isSome:
            sel.dragTo(entry, hit.get)
      of ueMouseUp:
        if ev.button == MouseLeft:
          sel.selecting = false
      of ueKeyDown:
        let primary = ModControl in ev.mods or ModSuper in ev.mods
        case ev.key
        of KeyC:
          if primary and sel.anchor != sel.head and b.writeClipboardFn != nil:
            discard b.writeClipboardFn(entry.selectedText(sel))
        of KeyA:
          if primary and entry.units.len > 0:
            sel.anchor = SelPoint(unit: 0, offset: 0)
            sel.head = SelPoint(unit: entry.units.high, offset: entry.units[^1].text.len)
        of KeyEscape:
          sel.clearSelection()
          b.clearFocus()
        else:
          discard
      else:
        discard

  proc renderSelectable(self: MarkdownRenderer, b: var UiBuilder, entry: Entry,
      syntaxTheme: Theme) {.gcsafe, raises: [].} =
    ## Wraps the markdown in a focusable node that handles text selection. Changing the selection
    ## only touches the small `SelectionState`, the parsed blocks stay untouched.
    b.node:
      b.debugName("markdown-selectable")
      discard b.fillX().fitY().layout(LayoutVertical).focusable({})
      let key = b.currentNode.id.uint64
      var sel = self.selections.getOrDefault(key)
      if sel == nil:
        sel = SelectionState()
        self.selections[key] = sel
      sel.lastUsed = self.tick
      if sel.entryId != cast[int](entry) or sel.revision != entry.revision:
        sel.clearSelection()
        sel.entryId = cast[int](entry)
        sel.revision = entry.revision
        sel.last.setLen(0)
        sel.current.setLen(0)
      elif sel.current.len > 0:
        sel.last = move(sel.current)
        sel.current = @[]
      b.handleSelectionEvents(sel, entry)
      sel.shown = sel.anchor != sel.head and b.isFocused()
      self.renderRoot(b, entry, syntaxTheme, sel)

    if self.selections.len > MaxGeometries:
      var stale: seq[uint64]
      for key, sel in self.selections:
        if sel.lastUsed < self.tick - MaxGeometries:
          stale.add key
      for key in stale:
        self.selections.del key

  proc renderEntry(self: MarkdownRenderer, b: var UiBuilder, entry: Entry, basePath: string) =
    prof("markdown.renderEntry")
    var syntaxTheme: Theme
    if self.services != nil:
      if self.services.getService(ThemeService).getSome(themes):
        syntaxTheme = themes.theme
    if self.services != nil and not self.vfs.isNil and b.backendType != UiBackendType.Terminal:
      for link in entry.images.mvalues:
        let path = self.vfs.resolveCachedImagePath(link.path, basePath)
        if path notin entry.loadedImages:
          entry.loadedImages[path] = acquireImage(self.vfs, path)
        if link.image != entry.loadedImages[path]:
          link.image = entry.loadedImages[path]
          entry.blocksValid = false
    if not entry.blocksValid:
      entry.blocks = splitBlocks(entry.text, entry.styles, entry.lines, entry.tables,
        entry.codeBlocks, entry.quoteDepths, images = entry.images)
      entry.units.setLen(0)
      var previousWasList = false
      assignUnits(entry.blocks, entry.units, entry.text, entry.styles, previousWasList)
      entry.blocksValid = true
      inc entry.revision
    if b.backendType == UiBackendType.Terminal:
      self.renderRoot(b, entry, syntaxTheme, nil)
    else:
      self.renderSelectable(b, entry, syntaxTheme)

  proc renderMarkdown*(b: var UiBuilder, text: string, basePath = "") =
    prof("markdown.renderMarkdown")
    var renderer: MarkdownRenderer
    {.cast(gcsafe).}:
      renderer = gRenderer
    if text.len == 0:
      return
    if renderer == nil:
      b.node:
        discard b.fillX().fitY().textStyleIndex(int(UiStyleIndexDefaultText))
          .wrapText().text(text)
      return
    let entry = renderer.getEntry(text)
    renderer.renderEntry(b, entry, basePath)

  proc renderMarkdownWithSyntaxMap*(b: var UiBuilder, text: string, syntaxMap: SyntaxMap, basePath = "") =
    prof("markdown.renderMarkdownWithSyntaxMap")
    var renderer: MarkdownRenderer
    {.cast(gcsafe).}:
      renderer = gRenderer
    if renderer == nil or syntaxMap.isNil:
      b.renderMarkdown(text, basePath)
      return
    if text.len == 0:
      return
    let entry = renderer.getExternalEntry(text, syntaxMap)
    renderer.renderEntry(b, entry, basePath)

  proc renderStreamingMarkdown*(b: var UiBuilder, text: string, owner: int32,
      messageId, blockId: string, basePath = "") =
    var renderer: MarkdownRenderer
    {.cast(gcsafe).}:
      renderer = gRenderer
    if renderer == nil:
      b.renderMarkdown(text, basePath)
      return
    let key: StreamKey = (owner, messageId, blockId)
    if text.len == 0:
      renderer.streams.del(key)
      return
    let entry = renderer.streamingEntry(text, key)
    if entry != nil:
      renderer.renderEntry(b, entry, basePath)
    else:
      b.node:
        discard b.fillX().fitY().textStyleIndex(int(UiStyleIndexDefaultText))
          .wrapText().text(text)

  proc clearMarkdownStreams*(owner: int32, messageId = "", blockId = "") =
    {.cast(gcsafe).}:
      if gRenderer != nil:
        var keys: seq[StreamKey]
        for key in gRenderer.streams.keys:
          if key.owner == owner and (messageId.len == 0 or key.message == messageId) and
              (blockId.len == 0 or key.content == blockId):
            keys.add key
        for key in keys:
          gRenderer.streams.del(key)

  proc clearMarkdownCache*() =
    {.cast(gcsafe).}:
      if gRenderer != nil:
        gRenderer.streams.clear()
        for entry in gRenderer.entries.values:
          for image in entry.loadedImages.values:
            image.releaseImage()
        for entry in gRenderer.externalEntries.values:
          for image in entry.loadedImages.values:
            image.releaseImage()
        gRenderer.entries.clear()
        gRenderer.geometries.clear()
        gRenderer.selections.clear()

  proc markdownOwnsFocus*(focusedNode: UiNodeId): bool =
    {.cast(gcsafe).}:
      return gRenderer != nil and focusedNode != noneNodeId() and
        gRenderer.selections.hasKey(focusedNode.uint64)

  proc init_module_markdown_renderer*() {.cdecl, exportc, dynlib.} =
    let services = getServices()
    {.cast(gcsafe).}:
      gRenderer = MarkdownRenderer(services: services, vfs: services.getServiceChecked(VFSService).vfs)
