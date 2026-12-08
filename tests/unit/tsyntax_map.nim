discard """
  action: "run"
  cmd: "nim $target --undef:useDynlib --nimblePath:./nimbleDir/simplePkgs $options $file"
  timeout: 500
  targets: "c"
"""

import std/[unittest, options, tables, strutils]
import nimsumtree/rope
import text/syntax_map
import treesitter/treesitter
from treesitter/api as ts import nil
import treesitter_json/treesitter_json/json
import misc/[arena, util, custom_async]
import treesitter_component, vfs
import theme, chroma

type RenderedHighlight = tuple[range: Range[Point], color: Color,
  fontStyle: set[FontStyle], fontScale: float]

proc newFixture(content: string): tuple[syntaxMap: SyntaxMap, query: TSQuery] =
  let language = treeSitterJson()
  let parser = ts.tsParserNew()
  defer: ts.tsParserDelete(parser)
  doAssert ts.tsParserSetLanguage(parser, language)
  let tree = TsTree(impl: ts.tsParserParseString(parser, nil,
    content.cstring, content.len.uint32))
  doAssert not tree.isNil
  const source = "(document) @test"
  var errorOffset: uint32
  var errorType: ts.TSQueryError
  let query = TSQuery(impl: ts.tsQueryNew(language, source.cstring,
    source.len.uint32, errorOffset.addr, errorType.addr))
  doAssert query.impl != nil
  let syntaxMap = newSyntaxMap()
  let highlighter = Highlighter.init(syntaxMap)
  highlighter.snapshot[].rope = Rope.new(content)
  highlighter.snapshot[].layers = @[SyntaxLayer(tree: tree, highlightQuery: query)]
  highlighter.snapshot[].layerIndex = buildLayerIndex(
    highlighter.snapshot[].layers, highlighter.snapshot[].rope)
  (syntaxMap, query)

proc render(syntaxMap: SyntaxMap, cached: bool, start = Point()): seq[RenderedHighlight] =
  let previous = gEnableSyntaxCache
  gEnableSyntaxCache = cached
  defer: gEnableSyntaxCache = previous
  let highlighter = Highlighter.init(syntaxMap)
  let theme = Theme()
  theme.colors["editor.foreground"] = color(1, 1, 1)
  theme.tokenColors["test"] = Style(
    foreground: color(1, 0, 0).some, fontStyle: {Bold}, fontScale: 1.25)
  theme.tokenColors["text.strong"] = Style(
    foreground: color(0, 0, 0, 0).some, fontStyle: {Bold})
  theme.tokenColors["text.emphasis"] = Style(
    foreground: color(0, 0, 0, 0).some, fontStyle: {Italic})
  theme.tokenColors["text.literal"] = Style(foreground: color(0, 1, 0).some)
  var arena = initArena()
  var chunks = StyledChunkIterator.init(highlighter.snapshot[].rope,
    arena.addr, highlighter.some, theme)
  chunks.seek(start)
  while chunks.next().getSome(chunk):
    if chunk.len > 0:
      result.add (chunk.point...chunk.endPoint, chunk.color,
        chunk.fontStyle, chunk.fontScale)

suite "Syntax map async parsing":
  test "file content loaded during parsing replaces the initial snapshot":
    let language = TSLanguage(languageId: "json", impl: treeSitterJson())
    let syntaxMap = newSyntaxMap()
    syntaxMap.setLanguage(language, nil, nil,
      Rope.new("[\n" & "1,\n".repeat(20000) & "1\n]"))
    syntaxMap.reparse()
    require syntaxMap.isParsingAsync
    syntaxMap.resetTree(Rope.new("[2]"))
    for i in 0..<2000:
      if not syntaxMap.isParsingAsync:
        break
      waitFor sleepAsync(1.milliseconds)
    require not syntaxMap.isParsingAsync
    check $syntaxMap.snapshot.rope == "[2]"
    require syntaxMap.snapshot.layers.len == 1
    check syntaxMap.tsTree.root.getRange.endByte == 3

  for reset in ["content", "language", "clear and language"]:
    test "discard in-flight results after resetting " & reset:
      let language = TSLanguage(languageId: "json", impl: treeSitterJson())
      let syntaxMap = newSyntaxMap()
      let initial = "[\n" & "1,\n".repeat(20000) & "1\n]"
      syntaxMap.setLanguage(language, nil, nil, Rope.new(initial))
      syntaxMap.reparse()
      require syntaxMap.isParsingAsync

      if reset == "content":
        syntaxMap.resetTree(Rope.new("[2]"))
      else:
        if reset == "clear and language":
          syntaxMap.clear()
        syntaxMap.setLanguage(language, nil, nil, Rope.new("[2]"))

      syntaxMap.addEdit(TSInputEdit(
        startIndex: 2, oldEndIndex: 2, newEndIndex: 3,
        startPosition: tsPoint(0, 2), oldEndPosition: tsPoint(0, 2),
        newEndPosition: tsPoint(0, 3)), Rope.new("[23]"))

      for i in 0..<2000:
        if not syntaxMap.isParsingAsync:
          break
        waitFor sleepAsync(1.milliseconds)
      require not syntaxMap.isParsingAsync
      check $syntaxMap.snapshot.rope == "[23]"
      require syntaxMap.snapshot.layers.len == 1
      check syntaxMap.tsTree.root.getRange.endByte == 4

suite "Syntax highlight cache":
  test "multiline highlights are clipped to each line before converting offsets":
    let (syntaxMap, query) = newFixture("[\n1\n]")
    defer: query.deinit()
    for cached in [false, true, true]:
      let chunks = syntaxMap.render(cached)
      check chunks.len == 3
      for row, chunk in chunks:
        check chunk.range == (point(row, 0)...point(row, 1))
        check chunk.color == color(1, 0, 0)
        check chunk.fontStyle == {Bold}

  test "cold and warm cache match uncached styling across leaves":
    let (syntaxMap, query) = newFixture("[\n" & "1,\n".repeat(200) & "2\n]")
    defer: query.deinit()
    let expected = syntaxMap.render(cached = false)
    check expected.len > 200
    for chunk in expected:
      check chunk.color == color(1, 0, 0)
      check chunk.fontStyle == {Bold}
      check chunk.fontScale == 1.25
    check syntaxMap.render(cached = true) == expected
    check syntaxMap.render(cached = true) == expected

  test "first render after edits matches uncached styling before reparsing":
    var content = "[\n" & "1,\n".repeat(200) & "2\n]"
    let (syntaxMap, query) = newFixture(content)
    defer: query.deinit()
    discard syntaxMap.render(cached = true)
    for i in 1..3:
      content.insert("1", 2)
      syntaxMap.addEdit(TSInputEdit(
        startIndex: 2, oldEndIndex: 2, newEndIndex: 3,
        startPosition: tsPoint(1, 0), oldEndPosition: tsPoint(1, 0),
        newEndPosition: tsPoint(1, 1)), Rope.new(content))
      syntaxMap.applyEdits()
      let expected = syntaxMap.render(cached = false)
      check syntaxMap.render(cached = true) == expected
      check syntaxMap.render(cached = true) == expected

  test "cold cache after seeking inside a leaf matches uncached styling":
    let (syntaxMap, query) = newFixture("[\n" & "1,\n".repeat(200) & "2\n]")
    defer: query.deinit()
    let start = Point(row: 5, column: 0)
    let expected = syntaxMap.render(cached = false, start = start)
    check syntaxMap.render(cached = true, start = start) == expected
    check syntaxMap.render(cached = true, start = start) == expected

  test "inline Markdown is highlighted after its language loads during parsing":
    const
      markdownHighlights = staticRead("../../languages/markdown/queries/highlights.scm")
      markdownInjections = staticRead("../../languages/markdown/queries/injections.scm")
      inlineHighlights = staticRead("../../languages/markdown_inline/queries/highlights.scm")
      inlineInjections = staticRead("../../languages/markdown_inline/queries/injections.scm")
      content = "A **bold** and *italic* with `code`."
    unloadTreesitterLanguage("markdown")
    unloadTreesitterLanguage("markdown_inline")
    defer:
      unloadTreesitterLanguage("markdown")
      unloadTreesitterLanguage("markdown_inline")
    let vfs = newVFSInMemory()
    waitFor vfs.write("markdown-highlights", markdownHighlights)
    waitFor vfs.write("markdown-injections", markdownInjections)
    waitFor vfs.write("app://languages/markdown_inline/queries/highlights.scm", inlineHighlights)
    waitFor vfs.write("app://languages/markdown_inline/queries/injections.scm", inlineInjections)
    let language = waitFor(getTreesitterLanguage(vfs, "markdown")).get
    let highlights = waitFor(language.queryFile(vfs, "highlights", "markdown-highlights")).get
    let injections = waitFor(language.queryFile(vfs, "injections", "markdown-injections")).get
    let component = newTreesitterComponent(vfs)
    let syntaxMap = component.syntaxMap
    syntaxMap.setLanguage(language, highlights, injections, Rope.new(content))
    syntaxMap.reparse()
    for i in 0..<1000:
      if not syntaxMap.isParsingAsync:
        break
      waitFor sleepAsync(1.milliseconds)
    require not syntaxMap.isParsingAsync
    check syntaxMap.snapshot.layers.len == 2
    for cached in [false, true, true]:
      var bold, italic, code: bool
      for chunk in syntaxMap.render(cached):
        let text = content[chunk.range.a.column.int..<chunk.range.b.column.int]
        if "bold" in text:
          bold = Bold in chunk.fontStyle
        if "italic" in text:
          italic = Italic in chunk.fontStyle
        if "code" in text:
          code = chunk.color == color(0, 1, 0)
      check bold
      check italic
      check code
