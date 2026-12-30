discard """
  action: "run"
  cmd: "nim $target -d:nuiDebug --cc:clang --passC:-Wno-incompatible-function-pointer-types --undef:useDynlib $options $file"
"""

include ../../modules/markdown_renderer
import std/[base64, math, unittest]
import nuigi/core/vecmath as nuiMath
import nuigi/core/array_view
import treesitter_component
from scripting_api import Backend

proc tableFixture(text: string, files: VFS = VFS(), rendererLoading = false): Entry =
  const injections = staticRead("../../languages/markdown/queries/injections.scm")
  let vfs = if files.isNil: newVFSInMemory() else: files
  let language = waitFor(getTreesitterLanguage(vfs, "markdown")).get
  let inlineLanguage = waitFor(getTreesitterLanguage(vfs, "markdown_inline")).get
  let injectionQuery = waitFor(language.query("injections", injections)).get
  let blockQuery = waitFor(language.query("renderer-blocks", BlockQuerySource)).get
  let inlineQuery = waitFor(inlineLanguage.query("renderer-inline", InlineQuerySource))
  let component = newTreesitterComponent(vfs)
  let syntaxMap = component.syntaxMap
  result = Entry(text: text, syntaxMap: syntaxMap)
  if rendererLoading:
    let renderer = MarkdownRenderer(vfs: vfs)
    let entry = result
    syntaxMap.loadInjectionLanguage = proc(languageName: string) {.gcsafe, raises: [].} =
      asyncSpawn renderer.loadInjectionLanguage(entry, languageName)
  syntaxMap.setLanguage(language, nil, injectionQuery, Rope.new(text))
  syntaxMap.reparse()
  for i in 0 ..< 2000:
    if not syntaxMap.isParsingAsync:
      break
    waitFor sleepAsync(1.milliseconds)
  doAssert not syntaxMap.isParsingAsync
  result.collectStyles(syntaxMap.snapshot, inlineQuery, blockQuery)

proc blocks(e: Entry): seq[MdBlock] =
  splitBlocks(e.text, e.styles, e.lines, e.tables, e.codeBlocks, e.quoteDepths, images = e.images)

proc plain(words: seq[Word]): string =
  for word in words:
    for run in word:
      result.add run.text
  result = result.strip()

proc measureTableText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement
    {.gcsafe, raises: [].} =
  result.size = nuiMath.vec2(text.len.float32 * fontSize * 0.5'f32, fontSize)

proc tableFrame(b: var UiBuilder, e: Entry, width: float32, external: bool,
    syntaxTheme: Theme = nil, input = UiInputSnapshot()) =
  let previous = gRenderer
  defer: gRenderer = previous
  gRenderer = MarkdownRenderer()
  if syntaxTheme != nil:
    gRenderer.services = Services()
    gRenderer.services.addService(ThemeService(theme: syntaxTheme))
  gRenderer.entries[e.text] = e
  gRenderer.externalEntries[cast[int](e.syntaxMap)] = e
  discard b.beginUiFrame(width, 1200, input)
  b.node:
    discard b.width(width).fitY()
    if external:
      b.renderMarkdownWithSyntaxMap(e.text, e.syntaxMap)
    else:
      b.renderMarkdown(e.text)
  b.endUiFrame()

proc streamingFrame(b: var UiBuilder, text: string) =
  discard b.beginUiFrame(400, 1200, UiInputSnapshot())
  b.node:
    discard b.width(400).fitY()
    b.renderStreamingMarkdown(text, 1, "message", "block")
  b.endUiFrame()

proc renderedText(b: UiBuilder): string =
  for index in 0 ..< b.frame.nodes.len:
    result.add $b.nodeText(index).text

suite "Streaming Markdown":
  test "retains parsed revisions and coalesces updates until parsing finishes":
    let renderer = MarkdownRenderer()
    let key: StreamKey = (1'i32, "message", "block")
    let first = Entry(text: "# First", styles: newSeq[uint8](7))
    let second = Entry(text: "# Second")
    let third = Entry(text: "# Third")
    renderer.entries[first.text] = first
    renderer.entries[second.text] = second
    renderer.entries[third.text] = third

    check renderer.streamingEntry(first.text, key) == first
    check renderer.streamingEntry(second.text, key) == first
    check renderer.streamingEntry(third.text, key) == first
    check renderer.streams[key].pending == second

    second.styles = newSeq[uint8](second.text.len)
    check renderer.streamingEntry(third.text, key) == second
    check renderer.streams[key].pending == third
    third.styles = newSeq[uint8](third.text.len)
    check renderer.streamingEntry(third.text, key) == third

  test "initial text stays unparsed and returning to the displayed revision does not regress":
    let renderer = MarkdownRenderer()
    let key: StreamKey = (1'i32, "message", "block")
    let first = Entry(text: "first")
    let second = Entry(text: "second")
    renderer.entries[first.text] = first
    renderer.entries[second.text] = second
    check renderer.streamingEntry(first.text, key) == nil
    first.styles = newSeq[uint8](first.text.len)
    check renderer.streamingEntry(first.text, key) == first
    check renderer.streamingEntry(second.text, key) == first
    second.styles = newSeq[uint8](second.text.len)
    check renderer.streamingEntry(first.text, key) == first
    check renderer.streams[key].pending == nil

  test "cache eviction retains streaming entries and releases them after cleanup":
    let renderer = MarkdownRenderer(tick: 200)
    let key: StreamKey = (1'i32, "message", "block")
    let entry = Entry(text: "retained", styles: newSeq[uint8](8))
    renderer.entries[entry.text] = entry
    renderer.streams[key] = StreamEntry(displayed: entry)
    for i in 0 .. MaxCachedEntries:
      renderer.entries[$i] = Entry(text: $i)
    renderer.evictOldEntries()
    check entry.text in renderer.entries
    renderer.streams.del(key)
    for i in 0 .. MaxCachedEntries:
      renderer.entries[$i] = Entry(text: $i)
    renderer.evictOldEntries()
    check entry.text notin renderer.entries

  test "stream retention is bounded and scoped to each view and block":
    let previousRenderer = gRenderer
    let renderer = MarkdownRenderer()
    gRenderer = renderer
    defer:
      clearMarkdownCache()
      gRenderer = previousRenderer
    let entry = Entry(text: "ready", styles: newSeq[uint8](5))
    renderer.entries[entry.text] = entry
    for i in 0 .. MaxStreamingEntries:
      discard renderer.streamingEntry(entry.text, (1'i32, "message", $i))
    check renderer.streams.len == MaxStreamingEntries
    check (1'i32, "message", "0") notin renderer.streams
    discard renderer.streamingEntry(entry.text, (2'i32, "message", "2"))
    check (1'i32, "message", "2") in renderer.streams
    clearMarkdownStreams(1, "message", "2")
    check (1'i32, "message", "2") notin renderer.streams
    check (2'i32, "message", "2") in renderer.streams
    clearMarkdownStreams(2)
    check (2'i32, "message", "2") notin renderer.streams

  test "asynchronous parsing eventually displays the latest streamed text":
    let files = newVFSInMemory()
    let services = Services()
    let platformService = PlatformService()
    services.addService(platformService)
    platformService.setPlatform(Platform())
    services.waitForServices()
    let language = waitFor(getTreesitterLanguage(files, "markdown")).get
    discard waitFor(getTreesitterLanguage(files, "markdown_inline"))
    const injections = staticRead("../../languages/markdown/queries/injections.scm")
    let injectionQuery = waitFor(language.query("injections", injections)).get
    let renderer = MarkdownRenderer(services: services, vfs: files,
      languageReady: true, language: language, injectionQuery: injectionQuery)
    let previousRenderer = gRenderer
    gRenderer = renderer
    defer:
      clearMarkdownCache()
      gRenderer = previousRenderer
    var b = newBuilder(measureTableText)
    let key: StreamKey = (1'i32, "message", "block")
    const first = "**First**"
    const second = "**Second**"
    const latest = "**Latest**"
    b.streamingFrame(first)
    check first in b.renderedText
    for i in 0 ..< 2000:
      b.streamingFrame(first)
      if renderer.streams[key].displayed != nil:
        break
      waitFor sleepAsync(1.milliseconds)
    require renderer.streams[key].displayed != nil
    check "First" in b.renderedText
    check first notin b.renderedText
    b.streamingFrame(second)
    check "First" in b.renderedText
    b.streamingFrame(latest)
    check "First" in b.renderedText
    var displayed: Entry
    for i in 0 ..< 2000:
      b.streamingFrame(latest)
      displayed = renderer.streams[key].displayed
      if displayed != nil and displayed.text == latest:
        break
      waitFor sleepAsync(1.milliseconds)
    require displayed != nil
    check displayed.text == latest
    check "Latest" in b.renderedText
    check latest notin b.renderedText
    clearMarkdownStreams(1, "message", "block")
    check key notin renderer.streams

suite "Markdown renderer tables":
  test "table blocks preserve surrounding prose, alignment and inline styles":
    let e = tableFixture("Before\n\n" &
      "| Left | Center | Right |\n| :--- | :---: | ---: |\n" &
      "| **bold** | *italic* | `mono` |\n\nAfter")
    let content = e.blocks()
    require content.len == 3
    check content[0].words.plain == "Before"
    check content[2].words.plain == "After"
    let table = content[1]
    check table.info.kind == TableBlock
    check table.alignments == @[FlexJustifyStart, FlexJustifyCenter, FlexJustifyEnd]
    require table.rows.len == 2
    check table.rows[0][0].plain == "Left"
    check table.rows[1][0].plain == "bold"
    check table.rows[1][1].plain == "italic"
    check table.rows[1][2].plain == "mono"
    check (table.rows[1][0][0][0].flags and FlagBold) != 0
    check (table.rows[1][1][0][0].flags and FlagItalic) != 0
    check (table.rows[1][2][0][0].flags and FlagCode) != 0

  test "empty, missing, excess and escaped-pipe cells retain their columns":
    let e = tableFixture("A | B | C\n--- | --- | ---\n" &
      "one | | three\nshort\nx | y | z | ignored\nleft\\|right | end |\n")
    let content = e.blocks()
    require content.len == 1
    let table = content[0]
    require table.rows.len == 5
    for row in table.rows:
      check row.len == 3
    check table.rows[1][0].plain == "one"
    check table.rows[1][1].plain == ""
    check table.rows[1][2].plain == "three"
    check table.rows[2][0].plain == "short"
    check table.rows[2][1].plain == ""
    check table.rows[3][2].plain == "z"
    check table.rows[4][0].plain == "left|right"
    check table.rows[4][1].plain == "end"
    check table.rows[4][2].plain == ""

  test "unparsed text and fenced table source remain plain text":
    const text = "| A | B |\n| --- | --- |\n| x | y |"
    let unparsed = splitBlocks(text, @[], initTable[int, LineInfo](),
      initTable[int, MarkdownTable]())
    require unparsed.len == 1
    check unparsed[0].info.kind == Paragraph
    check "|" in unparsed[0].words.plain
    let fenced = tableFixture("```\n" & text & "\n```")
    check fenced.tables.len == 0

  test "header-only tables and CRLF tables stop before following blocks":
    let header = tableFixture("| | Name |\n| --- | --- |\n")
    let headerBlocks = header.blocks()
    require headerBlocks.len == 1
    require headerBlocks[0].rows.len == 1
    check headerBlocks[0].rows[0][0].plain == ""
    check headerBlocks[0].rows[0][1].plain == "Name"
    let e = tableFixture("| A | B |\r\n| --- | --- |\r\n| | value |\r\n\r\n# After")
    let content = e.blocks()
    require content.len == 2
    check content[0].rows[1][0].plain == ""
    check content[0].rows[1][1].plain == "value"
    check content[1].info.kind == Heading
    check content[1].words.plain == "After"

  test "both APIs share columns and wrap cells without overlapping rows":
    let e = tableFixture("| A | B |\n| --- | ---: |\n" &
      "| one two three four five six seven eight | end |\n| last | next |")
    for external in [false, true]:
      var b = newBuilder(measureTableText)
      b.tableFrame(e, 280, external)
      var cells: seq[int]
      for i, node in b.frame.nodes:
        if node.debugName == "markdown-table-cell":
          cells.add i
      require cells.len == 6
      let first = b.frame.nodes[cells[0]]
      let second = b.frame.nodes[cells[1]]
      check abs(first.size.x - second.size.x) <= 1
      check first.size.x > 0
      for row in 0 ..< 3:
        let left = b.frame.nodes[cells[row * 2]]
        let right = b.frame.nodes[cells[row * 2 + 1]]
        check abs(left.pos.x - first.pos.x) < 1
        check abs(right.pos.x - second.pos.x) < 1
        check abs(left.pos.y - right.pos.y) < 1
        check abs(left.size.y - right.size.y) < 1
      let wrapped = b.frame.nodes[cells[2]]
      let last = b.frame.nodes[cells[4]]
      check wrapped.size.y > first.size.y
      check last.pos.y >= wrapped.pos.y + wrapped.size.y - 0.01
      var foundRightAligned = false
      var foundBoldHeader = false
      for i, node in b.frame.nodes:
        let text = b.nodeText(i)
        if text.text == "end ".uiString:
          foundRightAligned = true
          let cellX = b.absoluteNodePos(cells[3]).x
          check b.absoluteNodePos(i).x > cellX + second.size.x * 0.5
          check b.absoluteNodePos(i).x + node.size.x <= cellX + second.size.x
        elif text.text == "A ".uiString:
          foundBoldHeader = UiTextFlag.Bold in text.textFlags
      check foundRightAligned
      check foundBoldHeader
      b.tableFrame(e, 560, external)
      check b.frame.nodes[cells[0]].size.x > first.size.x

proc codeText(e: Entry, code: MarkdownCode): string =
  let lines = codeLines(e.text, code)
  for i, line in lines:
    if i > 0:
      result.add '\n'
    result.add e.text[line.first ..< line.last]

suite "Markdown renderer code blocks":
  test "fences preserve whitespace and literal Markdown without swallowing following blocks":
    let e = tableFixture("Before\n\n~~~unknown\n  **literal**\n\n\tindented  \n~~~\n\nAfter")
    let content = e.blocks()
    require content.len == 3
    check content[0].words.plain == "Before"
    check content[1].info.kind == CodeBlock
    check e.codeText(content[1].code) == "  **literal**\n\n\tindented  "
    check content[2].words.plain == "After"
    for external in [false, true]:
      var b = newBuilder(measureTableText)
      b.tableFrame(e, 400, external)
      var lines = 0
      var literal = ""
      for i, node in b.frame.nodes:
        if node.debugName == "markdown-code-line":
          inc lines
        let text = b.nodeText(i)
        if node.parent >= 0 and b.frame.nodes[node.parent].debugName == "markdown-code-line":
          literal.add $text.text
      check lines == 3
      check literal == "  **literal**    indented  "

  test "empty, unclosed, CRLF and indented code blocks":
    for (source, expected) in [
        ("```\n```\n", ""),
        ("```text\nstill open", "still open"),
        ("````\n```\n", "```"),
        ("```\n    ```", "    ```"),
        ("```\r\n  a\r\n\r\nb\r\n```\r\n", "  a\n\nb"),
        ("  ```\n  one\n    two\n  ```\n", "one\n  two"),
        ("\tone\n\t  two\n", "one\n  two"),
        ("    one\n      two\n\nAfter", "one\n  two")]:
      let e = tableFixture(source)
      let content = e.blocks()
      require content.len > 0
      check content[0].info.kind == CodeBlock
      check e.codeText(content[0].code) == expected

  test "long lines span rope leaves and separate code blocks retain their own lines":
    let longLine = "abcdefgh ".repeat(100)
    let e = tableFixture("```\n" & longLine & "\n```\n\nBetween\n\n```\nnext\n```")
    let content = e.blocks()
    require content.len == 3
    check content[0].info.kind == CodeBlock
    check content[1].words.plain == "Between"
    check content[2].info.kind == CodeBlock
    for external in [false, true]:
      var b = newBuilder(measureTableText)
      b.tableFrame(e, 280, external)
      var rendered = ""
      var lineCount = 0
      for i, node in b.frame.nodes:
        if node.debugName == "markdown-code-line":
          inc lineCount
        if node.parent >= 0 and b.frame.nodes[node.parent].debugName == "markdown-code-line":
          rendered.add $b.nodeText(i).text
      check lineCount == 2
      check rendered == longLine & "next"

  test "highlighted blocks render nested injected languages through both APIs":
    unloadTreesitterLanguage("javascript")
    unloadTreesitterLanguage("json")
    defer:
      unloadTreesitterLanguage("javascript")
      unloadTreesitterLanguage("json")
    let files = newVFSInMemory()
    waitFor files.write("app://languages/javascript/queries/highlights.scm",
      "(identifier) @variable\n(string_fragment) @string")
    waitFor files.write("app://languages/javascript/queries/injections.scm",
      "((string_fragment) @injection.content (#set! injection.language \"json\"))")
    waitFor files.write("app://languages/json/queries/highlights.scm",
      "(number) @number")
    waitFor files.write("app://languages/json/queries/injections.scm", "")
    let e = tableFixture("```javascript\nconst data = json`{\"n\": 42}`;\n```\n",
      files, rendererLoading = true)
    check "javascript" in e.requestedLanguages
    check "json" in e.requestedLanguages
    var javascript, nestedJson: bool
    for layer in e.syntaxMap.snapshot.layers:
      if layer.language == "javascript":
        javascript = layer.depth == 1
      elif layer.language == "json":
        nestedJson = layer.depth == 2
    check javascript
    check nestedJson
    let syntaxTheme = Theme()
    syntaxTheme.tokenColors["variable"] = Style(foreground: chroma.color(0, 1, 0).some)
    syntaxTheme.tokenColors["string"] = Style(foreground: chroma.color(0, 0, 1).some)
    syntaxTheme.tokenColors["number"] = Style(foreground: chroma.color(1, 0, 0).some,
      fontStyle: {theme.Bold})
    for external in [false, true]:
      var b = newBuilder(measureTableText)
      b.tableFrame(e, 400, external, syntaxTheme)
      var foundNumber, foundIdentifier: bool
      var rendered = ""
      for i, node in b.frame.nodes:
        if node.parent < 0 or b.frame.nodes[node.parent].debugName != "markdown-code-line":
          continue
        let text = b.nodeText(i)
        rendered.add $text.text
        check text.fontId == b.themeTextStyle(UiStyleIndexDefaultMono).fontId
        if text.text == "42".uiString:
          foundNumber = true
          check text.textColor == rgba(1, 0, 0, 1)
          check UiTextFlag.Bold in text.textFlags
        elif text.text == "data".uiString:
          foundIdentifier = true
          check text.textColor == rgba(0, 1, 0, 1)
      check foundNumber
      check foundIdentifier
      check rendered == "const data = json`{\"n\": 42}`;"

suite "Markdown renderer links":
  test "inline links and autolinks render labels and preserve nested formatting":
    let e = tableFixture("See [**bold** and `code`](https://example.com \"Title\") " &
      "<https://example.org> and <hello@example.org>.")
    let content = e.blocks()
    require content.len == 1
    check content[0].words.plain ==
      "See bold and code https://example.org and hello@example.org."
    var bold, code, uri, email: bool
    for word in content[0].words:
      for run in word:
        if run.text.strip() == "bold":
          bold = (run.flags and (FlagBold or FlagLink)) == (FlagBold or FlagLink)
        elif run.text.strip() == "code":
          code = (run.flags and (FlagCode or FlagLink)) == (FlagCode or FlagLink)
        elif run.text.strip() == "https://example.org":
          uri = (run.flags and FlagLink) != 0
        elif run.text.strip() == "hello@example.org":
          email = (run.flags and FlagLink) != 0
    check bold
    check code
    check uri
    check email

  test "reference links resolve labels while unresolved brackets and unloaded images stay literal":
    let e = tableFixture("[full][ID], [ID][], [id] and [missing]. ![alt](image.png)\n\n" &
      "[id]: https://example.com \"Title\"\n")
    let content = e.blocks()
    require content.len == 1
    check content[0].words.plain == "full, ID, id and [missing]. ![alt](image.png)"
    var linked = ""
    for word in content[0].words:
      for run in word:
        if (run.flags and FlagLink) != 0:
          linked.add run.text.strip()
    check linked == "fullIDid"

  test "empty labels disappear and code links remain literal":
    let e = tableFixture("[](https://example.com) `[](/code)`\n\n" &
      "```\n[label](https://example.com)\n```")
    let content = e.blocks()
    require content.len == 2
    check content[0].words.plain == "[](/code)"
    check e.codeText(content[1].code) == "[label](https://example.com)"
    var b = newBuilder(measureTableText)
    b.tableFrame(e, 400, false)
    for node in b.frame.nodes:
      check node.debugName != "markdown-link"

  test "both APIs expose hover and click feedback without changing content":
    let e = tableFixture("Before [link](https://example.com) after")
    for external in [false, true]:
      var b = newBuilder(measureTableText)
      b.tableFrame(e, 400, external)
      var link = -1
      for i, node in b.frame.nodes:
        if node.debugName == "markdown-link":
          link = i
      require link >= 0
      let id = b.frame.nodes[link].id
      let size = b.frame.nodes[link].size
      let pos = b.absoluteNodePos(link)
      let inside = nuiMath.vec2(pos.x + size.x * 0.5'f32, pos.y + size.y * 0.5'f32)
      b.tableFrame(e, 400, external, input = UiInputSnapshot(mouse: inside))
      b.tableFrame(e, 400, external, input = UiInputSnapshot(mouse: inside))
      check b.previousOutput.hoveredId == id
      check FillBackground in b.frame.nodes[link].flags
      check b.frame.nodes[link].size == size
      check UiTextFlag.Underline in b.nodeText(link).textFlags
      check b.nodeText(link).textColor == b.themeStyle(UiStyleIndexAccent)[].fillColor
      b.tableFrame(e, 400, external, input = UiInputSnapshot(mouse: inside,
        mousePressed: {MouseLeft}, mouseDown: {MouseLeft}))
      b.tableFrame(e, 400, external, input = UiInputSnapshot(mouse: inside,
        mouseReleased: {MouseLeft}))
      check b.previousOutput.clickedId == id
      b.tableFrame(e, 400, external, input = UiInputSnapshot(mouse: inside))
      check e.blocks()[0].words.plain == "Before link after"
      b.tableFrame(e, 400, external, input = UiInputSnapshot(mouse: nuiMath.vec2(390, 1190)))
      b.tableFrame(e, 400, external, input = UiInputSnapshot(mouse: nuiMath.vec2(390, 1190)))
      check FillBackground notin b.frame.nodes[link].flags

suite "Markdown renderer images":
  test "external previews retry when the syntax map is configured after the first frame":
    let files = newVFSInMemory()
    let language = waitFor(getTreesitterLanguage(files, "markdown")).get
    let services = Services()
    let platformService = PlatformService()
    services.addService(platformService)
    platformService.setPlatform(Platform())
    services.waitForServices()
    let renderer = MarkdownRenderer(services: services, vfs: files)
    let syntaxMap = newSyntaxMap()
    const text = "# Heading\n\n**bold**"
    let entry = renderer.getExternalEntry(text, syntaxMap)
    check entry.styles.len == 0
    syntaxMap.setLanguage(language, nil, nil, Rope.new(text))
    for i in 0 ..< 2000:
      discard renderer.getExternalEntry(text, syntaxMap)
      if entry.styles.len > 0:
        break
      waitFor sleepAsync(1.milliseconds)
    require entry.styles.len == text.len
    require entry.blocks().len == 2
    check entry.blocks()[0].info.kind == Heading

  test "read decode and upload failures do not disable formatting or other images":
    let previousServices = gServices
    let previousRenderer = gRenderer
    defer:
      clearMarkdownCache()
      gRenderer = previousRenderer
      gServices = previousServices
    let files = newVFSInMemory()
    const injections = staticRead("../../languages/markdown/queries/injections.scm")
    waitFor files.write("app://languages/markdown/queries/injections.scm", injections)
    waitFor files.write("invalid.png", "not an image")
    let gif = decode("R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAICRAEAOw==")
    waitFor files.write("upload.gif", gif)
    waitFor files.write("good.gif", gif)
    let platform = Platform(backend: Backend.Gui)
    let uploadAttempted = new(bool)
    platform.uploadImagePixelsImpl = proc(self: Platform, image: UiImageId, width, height: int,
        pixels: openArray[ColorRGBX]): UiImageId {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        uploadAttempted[] = true
        return UiImageId(0)
    gServices = Services()
    let platformService = PlatformService()
    gServices.addService(platformService)
    platformService.setPlatform(platform)
    gServices.addService(VFSService(vfs: files))
    gServices.waitForServices()
    let failedUpload = acquireImage(files, "upload.gif")
    defer: failedUpload.releaseImage()
    for i in 0 ..< 2000:
      if uploadAttempted[]:
        break
      waitFor sleepAsync(1.milliseconds)
    require uploadAttempted[]
    check not failedUpload.loaded
    platform.uploadImagePixelsImpl = proc(self: Platform, image: UiImageId, width, height: int,
        pixels: openArray[ColorRGBX]): UiImageId {.gcsafe, raises: [].} =
      UiImageId(42)
    const text = "# Before\n\n**bold** ![missing](missing.png)\n\n" &
      "![invalid](invalid.png)\n\n![upload](upload.gif)\n\n![good](good.gif)\n\n" &
      "## After\n\n*italic*"
    let parsed = tableFixture(text, files)
    for external in [false, true]:
      init_module_markdown_renderer()
      var b = newBuilder(measureTableText)
      var ready = false
      for i in 0 ..< 2000:
        discard b.beginUiFrame(400, 1200, UiInputSnapshot())
        b.node:
          discard b.width(400).fitY()
          if external:
            b.renderMarkdownWithSyntaxMap(text, parsed.syntaxMap)
          else:
            b.renderMarkdown(text)
        b.endUiFrame()
        for node in b.frame.nodes:
          if node.debugName == "markdown-image":
            ready = true
        if ready:
          break
        waitFor sleepAsync(1.milliseconds)
      require ready
      var bold, italic, beforeHeading, afterHeading: bool
      var fallback = ""
      for i, node in b.frame.nodes:
        let value = b.nodeText(i)
        if value.text == "bold ".uiString:
          bold = UiTextFlag.Bold in value.textFlags
        elif value.text == "italic ".uiString:
          italic = UiTextFlag.Italic in value.textFlags
        elif value.text == "Before ".uiString:
          beforeHeading = value.fontSize > b.themeTextStyle(UiStyleIndexDefaultText).fontSize
        elif value.text == "After ".uiString:
          afterHeading = value.fontSize > b.themeTextStyle(UiStyleIndexDefaultText).fontSize
        fallback.add $value.text
      check bold and italic and beforeHeading and afterHeading
      check "![missing](missing.png)" in fallback
      check "![invalid](invalid.png)" in fallback
      check "![upload](upload.gif)" in fallback
      clearMarkdownCache()

  test "Markdown documentation retains block and inline formatting":
    const markdown = staticRead("../../docs/markdown.md")
    let e = tableFixture(markdown)
    check e.styles.len == markdown.len
    check e.images.len > 0
    var headings, tables, codes: int
    for blk in e.blocks():
      case blk.info.kind
      of Heading: inc headings
      of TableBlock: inc tables
      of CodeBlock: inc codes
      else: discard
    check headings > 10
    check tables >= 2
    check codes >= 2

  test "inline and reference images keep destinations and code remains literal":
    let e = tableFixture("Before ![**alt**](<dir/my image.png> \"Title\") after\n\n" &
      "![full][ID] ![ID][] ![id] ![missing]\n\n[id]: image.gif\n\n" &
      "`![code](code.png)`\n\n```\n![fenced](fenced.png)\n```")
    check e.images.len == 4
    var paths: seq[string]
    for link in e.images.values:
      paths.add link.path
    paths.sort()
    check paths == @["dir/my image.png", "image.gif", "image.gif", "image.gif"]
    let content = e.blocks()
    check content[0].words.plain == "Before ![**alt**](<dir/my image.png> \"Title\") after"
    check content[2].words.plain == "![code](code.png)"

  test "both APIs draw shared textures in prose tables and quotes with aspect ratio":
    let e = tableFixture("Before ![alt](image.png) after\n\n" &
      "| Image |\n| --- |\n| ![cell](image.png) |\n\n> ![quote](image.png)")
    for link in e.images.mvalues:
      link.image = CachedImage(loaded: true, image: UiImageId(42), width: 800, height: 400)
    for external in [false, true]:
      var b = newBuilder(measureTableText)
      for i in 0 ..< 4:
        b.tableFrame(e, 400, external)
      var count = 0
      for node in b.frame.nodes:
        if node.debugName == "markdown-image":
          inc count
          check node.size.x > 1
          check node.size.x <= 400
          check abs(node.size.y * 2 - node.size.x) <= 1.0
          let command = b.frame.customCommands[node.commandsIndex - 1][0]
          check command.kind == CmdImage
          check command.imageId.uint64 == 42
          check command.size == node.size
          check command.premultipliedAlpha
      check count == 3

suite "Markdown renderer rules quotes and strikethrough":
  test "thematic breaks are standalone blocks and preserve surrounding content":
    for marker in ["---", "***", "___", "* * *"]:
      let e = tableFixture("Before\n\n" & marker & "\n\nAfter")
      let content = e.blocks()
      require content.len == 3
      check content[0].words.plain == "Before"
      check content[1].info.kind == RuleBlock
      check content[2].words.plain == "After"
      for external in [false, true]:
        var b = newBuilder(measureTableText)
        b.tableFrame(e, 400, external)
        var found = false
        for node in b.frame.nodes:
          if node.debugName == "markdown-rule":
            found = true
            check node.size.x == 400
            check node.size.y > 0
        check found

  test "strikethrough composes with bold italic links and inline code":
    let e = tableFixture("~~**bold** and *italic* and [link](/url) and `code`~~")
    let content = e.blocks()
    require content.len == 1
    check content[0].words.plain == "bold and italic and link and code"
    for word in content[0].words:
      for run in word:
        check (run.flags and FlagStrike) != 0
    for external in [false, true]:
      var b = newBuilder(measureTableText)
      b.tableFrame(e, 400, external)
      var count = 0
      for i, node in b.frame.nodes:
        let text = b.nodeText(i)
        if DrawText in node.flags and text.text.len > 0:
          inc count
          check UiTextFlag.Strikethrough in text.textFlags
      check count > 0

  test "quotes preserve paragraphs lazy continuation and nested blocks":
    let e = tableFixture("Before\n\n> **First**\nlazy continuation\n>\n" &
      "> Second\n>\n> > Nested\n>\n> ---\n>\n> - item\n\nAfter")
    let content = e.blocks()
    require content.len == 3
    check content[0].words.plain == "Before"
    check content[2].words.plain == "After"
    let quote = content[1]
    require quote.info.kind == QuoteBlock
    require quote.children.len == 5
    check quote.children[0].words.plain == "First lazy continuation"
    check quote.children[1].words.plain == "Second"
    check quote.children[2].info.kind == QuoteBlock
    check quote.children[2].children[0].words.plain == "Nested"
    check quote.children[3].info.kind == RuleBlock
    check quote.children[4].info.kind == ListItem
    check quote.children[4].words.plain == "item"
    for external in [false, true]:
      var b = newBuilder(measureTableText)
      b.tableFrame(e, 400, external)
      var quotes: seq[int]
      for i, node in b.frame.nodes:
        if node.debugName == "markdown-quote":
          quotes.add i
        check ">" notin $b.nodeText(i).text
      require quotes.len == 2
      check b.absoluteNodePos(quotes[1]).x > b.absoluteNodePos(quotes[0]).x
      check b.frame.nodes[quotes[1]].size.x < b.frame.nodes[quotes[0]].size.x

  test "quoted tables and code retain contents without container markers":
    let e = tableFixture("> | A | B |\n> | --- | --- |\n> | x | y |\n>\n" &
      "> ```\n>   code\n> \n> next\n> ```\n\nOutside")
    let content = e.blocks()
    require content.len == 2
    require content[0].info.kind == QuoteBlock
    require content[0].children.len == 2
    check content[0].children[0].info.kind == TableBlock
    check content[0].children[0].rows[1][0].plain == "x"
    check content[0].children[1].info.kind == CodeBlock
    let code = content[0].children[1].code
    var codeValue = ""
    for i, line in codeLines(e.text, code, e.styles):
      if i > 0:
        codeValue.add '\n'
      codeValue.add e.text[line.first ..< line.last]
    check codeValue == "  code\n\nnext"
    check content[1].words.plain == "Outside"
    for external in [false, true]:
      var b = newBuilder(measureTableText)
      b.tableFrame(e, 400, external)
      var rendered = ""
      for i, node in b.frame.nodes:
        if node.parent >= 0 and b.frame.nodes[node.parent].debugName == "markdown-code-line":
          rendered.add $b.nodeText(i).text
      check rendered == "  codenext"

  test "code stays literal and nested quote markers on one line are removed":
    let e = tableFixture(">> ~~nested~~\n\n`~~literal~~`\n\n```\n> quote\n---\n~~strike~~\n```")
    let content = e.blocks()
    require content.len == 3
    require content[0].info.kind == QuoteBlock
    require content[0].children[0].info.kind == QuoteBlock
    check content[0].children[0].children[0].words.plain == "nested"
    check content[1].words.plain == "~~literal~~"
    for word in content[1].words:
      for run in word:
        check (run.flags and FlagStrike) == 0
    check content[2].info.kind == CodeBlock
    check e.codeText(content[2].code) == "> quote\n---\n~~strike~~"

proc measureInlineText(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags,
    layout: UiTextLayoutOptions): UiTextArrangement {.gcsafe, raises: [].} =
  ## Fixed width characters wrapped at spaces, honoring the line layout options.
  let charWidth = fontSize * 0.5'f32
  var lineHeight = fontSize
  var ascent = fontSize * 0.8'f32
  if layout.lineHeight > 0:
    lineHeight = layout.lineHeight
    if layout.baseline > 0:
      ascent = layout.baseline
  var x = layout.firstLineOffset
  var widest = x
  var line = 0
  var index = 0
  while index < text.len:
    var last = index
    while last < text.len and text[last] != ' ':
      inc last
    var spaces = 0
    while last + spaces < text.len and text[last + spaces] == ' ':
      inc spaces
    let wordWidth = (last - index).float32 * charWidth
    if maxWidth > 0 and x > 0 and x + wordWidth > maxWidth:
      result.lineEnds.add x
      inc line
      x = 0
    if result.glyphs.len == 0 and wordWidth > 0:
      result.glyphs.add UiTextArrangementGlyph(pos: nuiMath.vec2(x, line.float32 * lineHeight + ascent))
    x += wordWidth + spaces.float32 * charWidth
    widest = max(widest, x)
    index = last + spaces
  result.ascent = ascent
  result.descent = ascent - lineHeight
  result.numLines = int32(line + 1)
  result.lastLineWidth = x
  result.lineEnds.add x
  result.size = nuiMath.vec2(widest, (line + 1).float32 * lineHeight)

proc measureInlineBase(text: openArray[char], fontId: UiFontId,
    fontSize, maxWidth: float32, textFlags: UiTextFlags): UiTextArrangement
    {.gcsafe, raises: [].} =
  measureInlineText(text, fontId, fontSize, maxWidth, textFlags, UiTextLayoutOptions())

suite "Markdown inline layout":
  test "headings reserve vertical space at different font sizes":
    let e = tableFixture("Before\n\n# Heading\n\nAfter")
    for fontSize in [16.0'f32, 24.0'f32]:
      for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
        var b = newBuilder(measureInlineBase)
        b.themeTextStyle(UiStyleIndexDefaultText).fontSize = fontSize
        b.backendType = backend
        b.measureTextLayout = measureInlineText
        b.tableFrame(e, 400, false)
        var found = false
        for i, node in b.frame.nodes:
          if ($b.nodeText(i).text).startsWith("Heading"):
            let content = b.frame.nodes[int(node.parent)]
            let heading = b.frame.nodes[int(content.parent)]
            let padding = b.nodeStyle(heading.unsafeAddr).paddingY
            check padding >= (if backend == UiBackendType.Terminal: 1.0'f32 else: round(fontSize * 0.6'f32))
            check heading.size.y >= content.size.y + 2 * padding
            found = true
        check found

  test "styled runs continue each other and share one line grid":
    let e = tableFixture("Hello **bold** world and more words that wrap around")
    var b = newBuilder(measureInlineBase)
    b.measureTextLayout = measureInlineText
    b.tableFrame(e, 200, false)
    var runs: seq[int]
    for i in 0 ..< b.frame.nodes.len:
      if b.nodeText(i).layout.lineHeight > 0:
        runs.add i
    require runs.len == 3
    let fs = b.themeTextStyle(UiStyleIndexDefaultText).fontSize
    let cw = fs * 0.5'f32
    check b.nodeText(runs[0]).layout.firstLineOffset == 0
    check abs(b.nodeText(runs[1]).layout.firstLineOffset - 6 * cw) < 0.01
    check abs(b.nodeText(runs[2]).layout.firstLineOffset - 11 * cw) < 0.01
    let last = b.frame.nodes[runs[2]]
    check abs(last.size.y - 2 * round(fs * 1.4)) < 0.01
    check abs(b.frame.nodes[int(last.parent)].size.y - 2 * round(fs * 1.4)) < 0.01
    for run in runs:
      check b.frame.nodes[run].size.x == 200
      check b.nodeText(run).layout.lineHeight == b.nodeText(runs[0]).layout.lineHeight

  test "links get one hit node per line and their text does not take hover":
    let e = tableFixture("[a long link that wraps](https://example.com)")
    var b = newBuilder(measureInlineBase)
    b.measureTextLayout = measureInlineText
    b.tableFrame(e, 100, false)
    var hits: seq[int]
    for i, node in b.frame.nodes:
      if node.debugName == "markdown-link":
        hits.add i
    check hits.len == 2
    let fs = b.themeTextStyle(UiStyleIndexDefaultText).fontSize
    for hit in hits:
      check abs(b.frame.nodes[hit].size.y - round(fs * 1.4)) < 0.01
    check abs(b.frame.nodes[hits[1]].pos.y - b.frame.nodes[hits[0]].pos.y - round(fs * 1.4)) < 0.01
    for i, node in b.frame.nodes:
      if b.nodeText(i).layout.lineHeight > 0:
        check NoHover in node.flags

  test "ordered and unordered markers indent wrapped content on both backends":
    let e = tableFixture("- unordered text with enough words to wrap\n\n" &
      "12. ordered text with enough words to wrap\n\n- [x] checked")
    let content = e.blocks()
    require content.len == 3
    check content[1].info.marker == "12."
    check content[1].words.plain == "ordered text with enough words to wrap"
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      for external in [false, true]:
        var b = newBuilder(measureInlineBase)
        b.backendType = backend
        b.measureTextLayout = measureInlineText
        b.tableFrame(e, 120, external)
        var bullet, number, orderedText, checkbox = -1
        for i, node in b.frame.nodes:
          let text = $b.nodeText(i).text
          if text == "• ": bullet = i
          elif text == "12. ": number = i
          elif text.startsWith("ordered "): orderedText = i
          elif text == "[x] ": checkbox = i
        require bullet >= 0 and number >= 0 and orderedText >= 0 and checkbox >= 0
        check b.absoluteNodePos(bullet).x > 0
        check b.absoluteNodePos(number).x == b.absoluteNodePos(bullet).x
        check b.absoluteNodePos(orderedText).x >=
          b.absoluteNodePos(number).x + b.frame.nodes[number].size.x - 0.01
        if backend == UiBackendType.Graphical:
          check b.frame.nodes[orderedText].size.y >
            b.themeTextStyle(UiStyleIndexDefaultText).fontSize

  test "empty numbered list items retain their marker":
    let e = tableFixture("1.\n2. next\n")
    let content = e.blocks()
    require content.len == 2
    check content[0].info.marker == "1."
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureInlineBase)
      b.backendType = backend
      b.measureTextLayout = measureInlineText
      b.tableFrame(e, 120, false)
      check "1. " in b.renderedText
      check "2. " in b.renderedText

  test "heading rules and code backgrounds are rendered on both APIs":
    let e = tableFixture("# First\n\n## Second\n\n### Third\n\n" &
      "Before `inline code that wraps onto several lines` after\n\n```\ncode\n```")
    for external in [false, true]:
      var b = newBuilder(measureInlineBase)
      b.measureTextLayout = measureInlineText
      b.tableFrame(e, 100, external)
      var rules, backgrounds, codeBlock: int
      for node in b.frame.nodes:
        if node.debugName == "markdown-heading-rule":
          inc rules
          check node.size.x == 100
          check node.size.y > 0
        elif node.debugName == "markdown-inline-code":
          inc backgrounds
          check b.nodeStyle(node.unsafeAddr).cornerRadius > 0
          check node.size.x > 0 and node.size.x <= 100
        elif node.debugName == "markdown-code":
          inc codeBlock
          check b.nodeStyle(node.unsafeAddr).fillColor == b.themeStyle(UiStyleIndexHeader)[].fillColor
      check rules == 2
      check backgrounds >= 2
      check codeBlock == 1

  test "code block background follows the theme and falls back after switching":
    let e = tableFixture("```\ncode\n```")
    let themed = Theme()
    themed.colors["markdown-code.background"] = chroma.color(0.1, 0.2, 0.3, 0.8)
    for external in [false, true]:
      var b = newBuilder(measureInlineBase)
      b.measureTextLayout = measureInlineText
      for syntaxTheme in [themed, Theme()]:
        b.tableFrame(e, 100, external, syntaxTheme)
        var found = false
        for node in b.frame.nodes:
          if node.debugName == "markdown-code":
            found = true
            let expected = if syntaxTheme == themed: rgba(0.1, 0.2, 0.3, 0.8)
              else: b.themeStyle(UiStyleIndexHeader)[].fillColor
            check b.nodeStyle(node.unsafeAddr).fillColor == expected
        check found

  test "inline code uses the code background in prose lists and tables":
    let e = tableFixture("`prose`\n\n- `list`\n\n| `head` | right |\n| --- | ---: |\n| `left` | `cell` |\n")
    let themed = Theme()
    themed.colors["markdown-code.background"] = chroma.color(0.1, 0.2, 0.3, 0.8)
    for external in [false, true]:
      for inlineLayout in [false, true]:
        var b = newBuilder(measureInlineBase)
        if inlineLayout:
          b.measureTextLayout = measureInlineText
        for syntaxTheme in [themed, Theme()]:
          b.tableFrame(e, 400, external, syntaxTheme)
          let expected = if syntaxTheme == themed: rgba(0.1, 0.2, 0.3, 0.8)
            else: b.themeStyle(UiStyleIndexHeader)[].fillColor
          var count = 0
          for node in b.frame.nodes:
            if node.debugName == "markdown-inline-code":
              inc count
              check b.nodeStyle(node.unsafeAddr).fillColor == expected
          check count >= 5

  test "editor scroll content applies horizontal padding without changing terminal width":
    let e = tableFixture("Preview")
    let previous = gRenderer
    defer: gRenderer = previous
    gRenderer = MarkdownRenderer()
    gRenderer.entries[e.text] = e
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      var b = newBuilder(measureInlineBase)
      b.backendType = backend
      b.measureTextLayout = measureInlineText
      for frame in 0 .. 1:
        discard b.beginUiFrame(400, 200, UiInputSnapshot())
        b.node:
          discard b.size(400, 200)
          b.scrollBox:
            discard b.fillX().fitY().paddingX(
              if b.backendType == UiBackendType.Terminal: 0.0'f32 else: 50.0'f32)
            b.renderMarkdown(e.text)
        b.endUiFrame()
      var textNode = -1
      for i in 0 ..< b.frame.nodes.len:
        if ($b.nodeText(i).text).startsWith("Preview"):
          textNode = i
      require textNode >= 0
      let expected = if backend == UiBackendType.Terminal: 0.0'f32 else: 50.0'f32
      check abs(b.absoluteNodePos(textNode).x - expected) < 0.01
      if backend == UiBackendType.Graphical:
        check abs(b.frame.nodes[textNode].size.x - 300) < 0.01

suite "Markdown culling":
  test "blocks entering the viewport do not overlap their neighbours":
    var text = ""
    for i in 0 ..< 12:
      text.add "Paragraph " & $i & " with `code` and enough words to wrap over several lines in a narrow view\n\n"
    text.add "| Mission | Nodes | Target |\n| --- | --- | --- |\n"
    text.add "| `MFA_TUT_TRN` (Mission.Tutorial, the main train tutorial) | 3 nodes behind a `FlowNode` with several words that wrap | `Mission.Test.2` |\n"
    text.add "| second | Timer (10 s) then SetObjectivePhase Open | `Mission.Tutorial.Glider.CollectIso` (the tutorial's tag) |\n\n"
    text.add "Root cause of the ticket: `MFA_TUT_TRN`. The main tutorial starts with every new game and keeps on going for a few lines.\n\n"
    for i in 0 ..< 12:
      text.add "Tail " & $i & " paragraph with some words\n\n"
    let e = tableFixture(text)
    var b = newBuilder(measureInlineBase)
    b.measureTextLayout = measureInlineText
    let previous = gRenderer
    defer: gRenderer = previous
    gRenderer = MarkdownRenderer()
    gRenderer.entries[e.text] = e
    var culledFrames = 0
    for frame in 0 ..< 12:
      let scroll = if frame < 5: 0.0'f32 else: 500.0'f32
      discard b.beginUiFrame(300, 200, UiInputSnapshot())
      b.node:
        discard b.size(300, 200).maskChildren()
        b.node:
          discard b.position(0, -scroll).width(300).fitY()
          b.renderMarkdown(e.text)
      b.endUiFrame()
      var parent = -1
      for i, node in b.frame.nodes:
        if node.debugName == "markdown-culled":
          inc culledFrames
        if node.debugName == "markdown-table":
          parent = int(b.frame.nodes[int(node.parent)].parent)
      if parent < 0:
        continue
      var prevBottom = -1000.0'f32
      for child in b.children(parent, b.frame.addr):
        let n = b.frame.nodes[child]
        check n.pos.y >= prevBottom - 0.01
        prevBottom = n.pos.y + n.size.y
    check culledFrames > 0

  test "every block type keeps its height when it enters the viewport":
    var text = ""
    for i in 0 ..< 3:
      text.add "Intro " & $i & " with `code` and enough words to wrap over several lines in a narrow view\n\n"
    for i in 0 ..< 3:
      text.add "# Heading " & $i & " that is long enough to wrap\n\n"
      text.add "- item one with enough words to wrap over several lines in a narrow view\n- item two\n\n"
      text.add "12. ordered with enough words to wrap over several lines in a narrow view\n\n"
      text.add "- [x] checked item with enough words to wrap over several lines in a narrow view\n\n"
      text.add "> quote with enough words to wrap over several lines in a narrow view\n> second line\n\n"
      text.add "```\ncode line one\ncode line two that is rather long and should not wrap at all\n```\n\n"
      text.add "---\n\n"
      text.add "| A | B |\n| --- | ---: |\n| one two three four five six seven eight nine ten | end |\n| `x` | y |\n\n"
      text.add "> | A | B |\n> | - | - |\n> | quoted table cell that wraps around | y |\n\n"
      text.add "Paragraph " & $i & " with **bold** and [a link that wraps](https://example.com) words and words\n\n"
    let e = tableFixture(text)
    for backend in [UiBackendType.Graphical, UiBackendType.Terminal]:
      let previous = gRenderer
      defer: gRenderer = previous
      proc frame(b: var UiBuilder, viewport, scroll: float32): int =
        discard b.beginUiFrame(300, viewport, UiInputSnapshot())
        b.node:
          discard b.size(300, viewport).maskChildren()
          b.node:
            discard b.position(0, -scroll).width(300).fitY()
            b.renderMarkdown(e.text)
        b.endUiFrame()
        for i, node in b.frame.nodes:
          if node.debugName == "markdown-culled" or (node.debugName == "markdown" and node.parent >= 0 and b.frame.nodes[int(node.parent)].debugName != "markdown"):
            return i
        return -1

      gRenderer = MarkdownRenderer()
      gRenderer.entries[e.text] = e
      var reference = newBuilder(measureInlineBase)
      reference.backendType = backend
      reference.measureTextLayout = measureInlineText
      var parent = -1
      for i in 0 ..< 5:
        parent = reference.frame(100000, 0)
      require parent >= 0
      var tops, heights: seq[float32]
      for child in reference.children(parent, reference.frame.addr):
        tops.add reference.frame.nodes[child].pos.y
        heights.add reference.frame.nodes[child].size.y
      require tops.len >= 20

      gRenderer = MarkdownRenderer()
      gRenderer.entries[e.text] = e
      var b = newBuilder(measureInlineBase)
      b.backendType = backend
      b.measureTextLayout = measureInlineText
      let total = tops[^1] + heights[^1]
      var scrolls: seq[float32]
      for i in 0 ..< 4:
        scrolls.add 0
      var scroll = 0.0'f32
      while scroll < total:
        scrolls.add scroll
        scroll += 170
      var culled = false
      for s in scrolls:
        let p = b.frame(200, s)
        require p >= 0
        for i, node in b.frame.nodes:
          if node.debugName == "markdown-culled":
            culled = true
        for child in b.children(p, b.frame.addr):
          let n = b.frame.nodes[child]
          var matched = false
          for i in 0 ..< tops.len:
            if abs(tops[i] - n.pos.y) < 0.01:
              matched = true
              check abs(heights[i] - n.size.y) < 0.01
          check matched
      check culled

suite "Markdown selection":
  proc selectionBlocks(e: Entry): seq[MdBlock] =
    result = e.blocks()
    e.units.setLen(0)
    var previousWasList = false
    assignUnits(result, e.units, e.text, e.styles, previousWasList)

  test "copying joins paragraphs list items and code":
    let e = tableFixture("Hello **world**\n\n- one\n- two\n\n```\na\tb\n```\n")
    var sel = SelectionState()
    discard selectionBlocks(e)
    require e.units.len == 4
    check e.units[0].text == "Hello world"
    check e.units[3].text == "a   b"
    sel.anchor = SelPoint(unit: 0, offset: 6)
    sel.head = SelPoint(unit: 3, offset: 1)
    check e.selectedText(sel) == "world\n\n• one\n• two\n\na"
    swap(sel.anchor, sel.head)
    check e.selectedText(sel) == "world\n\n• one\n• two\n\na"

  test "highlight is only built for the selected range of shown selections":
    let e = tableFixture("Hello world\n\n```\ncode\n```\n")
    let content = selectionBlocks(e)
    var sel = SelectionState()
    sel.anchor = SelPoint(unit: 0, offset: 0)
    sel.head = SelPoint(unit: 1, offset: 2)
    var b = newBuilder(measureInlineBase)
    b.measureTextLayout = measureInlineText
    for shown in [false, true]:
      sel.shown = shown
      var highlights = 0
      for frame in 0 .. 1:
        discard b.beginUiFrame(400, 200, UiInputSnapshot())
        b.node:
          discard b.size(400, 200)
          b.renderBlocks(content, e.text, e.syntaxMap, nil, e.styles, sel)
        b.endUiFrame()
        highlights = 0
        for node in b.frame.nodes:
          if node.debugName == "markdown-selection":
            inc highlights
      check highlights == (if shown: 2 else: 0)
      check sel.current.len > 0

  test "pointer positions map to text offsets":
    let e = tableFixture("Hello world")
    discard selectionBlocks(e)
    let unit = e.units[0]
    var b = newBuilder(measureInlineBase)
    b.measureTextLayout = measureInlineText
    discard b.beginUiFrame(400, 200, UiInputSnapshot())
    b.endUiFrame()
    check b.inlineOffsetAt(unit.runs, 1.0'f32, 400, -5, 1) == 0
    check b.inlineOffsetAt(unit.runs, 1.0'f32, 400, 5000, 1) == 11
    let fontSize = b.themeTextStyle(UiStyleIndexDefaultText).fontSize
    let middle = b.inlineOffsetAt(unit.runs, 1.0'f32, 400, fontSize * 0.5'f32 * 5.2'f32, 1)
    check middle == 5

  test "pointers past the end of a run belong to the following runs":
    let e = tableFixture("ab **cd** *ef* gh")
    discard selectionBlocks(e)
    let unit = e.units[0]
    require unit.runs.len == 4
    var b = newBuilder(measureInlineBase)
    b.measureTextLayout = measureInlineText
    discard b.beginUiFrame(400, 200, UiInputSnapshot())
    b.endUiFrame()
    let charWidth = b.themeTextStyle(UiStyleIndexDefaultText).fontSize * 0.5'f32
    for (characters, offset) in [(0.4'f32, 0), (4.2'f32, 4), (7.3'f32, 7), (10.8'f32, 11)]:
      check b.inlineOffsetAt(unit.runs, 1.0'f32, 400, characters * charWidth, 1) == offset

  test "dragging after a double or triple click keeps the granularity":
    let e = tableFixture("one two three\n\nfour five\n\nsix")
    discard selectionBlocks(e)
    var sel = SelectionState()
    sel.mode = SelectWords
    sel.anchor = SelPoint(unit: 0, offset: 4)
    sel.head = SelPoint(unit: 0, offset: 7)
    sel.origin = (sel.anchor, sel.head)
    sel.dragTo(e, SelPoint(unit: 1, offset: 6))
    check e.selectedText(sel) == "two three\n\nfour five"
    sel.dragTo(e, SelPoint(unit: 0, offset: 10))
    check e.selectedText(sel) == "two three"
    sel.dragTo(e, SelPoint(unit: 0, offset: 1))
    check e.selectedText(sel) == "one two"
    sel.mode = SelectBlocks
    sel.origin = (SelPoint(unit: 1, offset: 0), SelPoint(unit: 1, offset: 9))
    sel.dragTo(e, SelPoint(unit: 2, offset: 1))
    check e.selectedText(sel) == "four five\n\nsix"
    sel.dragTo(e, SelPoint(unit: 0, offset: 5))
    check e.selectedText(sel) == "one two three\n\nfour five"
